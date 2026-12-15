# Filter: hoist conditional expressions used as call arguments.
#
# Crystal has no ternary operator, so a Ruby ternary becomes an `if` expression.
# Crystal prints those multi-line, which its own parser rejects inside brackets:
#
#   val[k.kind_of?(String) ? str_to_sym(k) : k] = val.delete(k)
#
#     val[if k.is_a?(String)     <- Error: expecting token ']', not 'if'
#        ...
#       end] = ...
#
# Wrapping in parentheses also works, but the wrapper does not survive: Crystal's
# transformer returns the inner node when an Expressions holds only one, so any
# later pass collapses it again -- and whether a later pass runs depends on the
# position, which made the bug intermittent.
#
# Hoisting to a temporary is immune to that. The statement order is unchanged,
# so evaluation order is preserved.

require "compiler/crystal/syntax"

module Railcar
  class ConditionalArguments < Crystal::Transformer
    @counter = 0

    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      Hoist.new(([] of Crystal::ASTNode), self).transform(node)
    end

    def next_name : String
      @counter += 1
      "__railcar_cond#{@counter}"
    end

    class Hoist < Crystal::Transformer
      def initialize(@hoisted : Array(Crystal::ASTNode), @outer : ConditionalArguments)
      end

      # Every expression list is its own statement scope. Hoisting into the
      # enclosing list would move a method's temporary to the top level (or a
      # block's temporary outside the block), leaving its inputs undefined
      # where the temporary is used.
      def transform(node : Crystal::Expressions) : Crystal::ASTNode
        statements = [] of Crystal::ASTNode
        node.expressions.each do |statement|
          inner = [] of Crystal::ASTNode
          cleaned = Hoist.new(inner, @outer).transform(statement)
          statements.concat(inner)
          statements << cleaned
        end
        Crystal::Expressions.new(statements)
      end

      def transform(node : Crystal::Call) : Crystal::ASTNode
        node.obj = node.obj.try(&.transform(self))
        node.args = node.args.map { |a| argument(a) }
        node.named_args = node.named_args.try(&.map { |na|
          Crystal::NamedArgument.new(na.name, argument(na.value)).as(Crystal::NamedArgument)
        })
        node.block = node.block.try(&.transform(self))
        node
      end

      # A block body is its own statement list.
      def transform(node : Crystal::Block) : Crystal::Block
        node.body = scope(node.body)
        node
      end

      def transform(node : Crystal::Def) : Crystal::ASTNode
        node.body = scope(node.body)
        node
      end

      def transform(node : Crystal::If) : Crystal::ASTNode
        node.cond = node.cond.transform(self).as(Crystal::ASTNode)
        node.then = scope(node.then)
        node.else = scope(node.else)
        node
      end

      def transform(node : Crystal::Unless) : Crystal::ASTNode
        node.cond = node.cond.transform(self).as(Crystal::ASTNode)
        node.then = scope(node.then)
        node.else = scope(node.else)
        node
      end

      def transform(node : Crystal::While) : Crystal::ASTNode
        node.cond = node.cond.transform(self).as(Crystal::ASTNode)
        node.body = scope(node.body)
        node
      end

      def transform(node : Crystal::Until) : Crystal::ASTNode
        node.cond = node.cond.transform(self).as(Crystal::ASTNode)
        node.body = scope(node.body)
        node
      end

      def transform(node : Crystal::Case) : Crystal::ASTNode
        node.cond = node.cond.try(&.transform(self)).try(&.as(Crystal::ASTNode))
        node.whens.each do |when_node|
          when_node.body = scope(when_node.body)
        end
        node.else = scope(node.else)
        node
      end

      def transform(node : Crystal::ExceptionHandler) : Crystal::ASTNode
        node.body = scope(node.body)
        node.rescues.try &.each do |rescue_node|
          rescue_node.body = scope(rescue_node.body)
        end
        node.else = node.else.try { |else_body| scope(else_body) }
        node.ensure = node.ensure.try { |ensure_body| scope(ensure_body) }
        node
      end

      def transform_scope(body : Crystal::ASTNode?) : Crystal::ASTNode?
        return nil unless body
        inner = [] of Crystal::ASTNode
        cleaned = Hoist.new(inner, @outer).transform(body)
        inner.empty? ? cleaned : Crystal::Expressions.new(inner + [cleaned])
      end

      private def scope(body : Crystal::ASTNode?) : Crystal::ASTNode
        transform_scope(body) || Crystal::Nop.new.as(Crystal::ASTNode)
      end

      # Array and hash literals hit the same parser rule.
      def transform(node : Crystal::ArrayLiteral) : Crystal::ASTNode
        node.elements = node.elements.map { |e| argument(e) }
        node
      end

      def transform(node : Crystal::HashLiteral) : Crystal::ASTNode
        node.entries = node.entries.map do |entry|
          Crystal::HashLiteral::Entry.new(argument(entry.key), argument(entry.value))
        end
        node
      end

      private def argument(node : Crystal::ASTNode) : Crystal::ASTNode
        value = node.transform(self)
        return value unless value.is_a?(Crystal::If) || value.is_a?(Crystal::Unless)

        name = @outer.next_name
        @hoisted << Crystal::Assign.new(Crystal::Var.new(name), value).as(Crystal::ASTNode)
        Crystal::Var.new(name).as(Crystal::ASTNode)
      end
    end
  end
end
