# Filter: hoist constant assignments out of expressions.
#
# Ruby allows a constant to be assigned anywhere an expression is:
#
#   VERSION_NUMBERS = [VERSION_MAJOR = 3, VERSION_MINOR = 3]
#
# Crystal rejects it -- "dynamic constant assignment" -- because constants may
# only be declared at the top level or inside a type, never in the middle of an
# expression.
#
# The Ruby meaning is sequential, so hoisting preserves it exactly:
#
#   VERSION_MAJOR = 3
#   VERSION_MINOR = 3
#   VERSION_NUMBERS = [VERSION_MAJOR, VERSION_MINOR]

require "compiler/crystal/syntax"

module Railcar
  class ConstantHoist < Crystal::Transformer
    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      statements = [] of Crystal::ASTNode

      node.expressions.each do |statement|
        hoisted = [] of Crystal::ASTNode

        cleaned = if statement.is_a?(Crystal::Assign)
                    assign = statement.as(Crystal::Assign)
                    # The statement's own target stays where it is; only
                    # constants nested inside its value move out.
                    assign.value = Hoist.new(hoisted).transform(assign.value)
                    assign.as(Crystal::ASTNode)
                  else
                    Hoist.new(hoisted).transform(statement)
                  end

        statements.concat(hoisted)
        statements << cleaned
      end

      Crystal::Expressions.new(statements)
    end

    # Replaces a nested constant assignment with a read of the constant, and
    # collects the assignment itself.
    class Hoist < Crystal::Transformer
      def initialize(@hoisted : Array(Crystal::ASTNode))
      end

      def transform(node : Crystal::Assign) : Crystal::ASTNode
        if node.target.is_a?(Crystal::Path)
          node.value = Hoist.new(@hoisted).transform(node.value)
          @hoisted << node
          return node.target
        end
        node.value = node.value.transform(self)
        node
      end

      def transform(node : Crystal::Expressions) : Crystal::ASTNode
        node.expressions = node.expressions.map { |e| e.transform(self).as(Crystal::ASTNode) }
        node
      end

      def transform(node : Crystal::ArrayLiteral) : Crystal::ASTNode
        node.elements = node.elements.map { |e| e.transform(self).as(Crystal::ASTNode) }
        node
      end

      def transform(node : Crystal::HashLiteral) : Crystal::ASTNode
        node.entries = node.entries.map do |entry|
          Crystal::HashLiteral::Entry.new(
            entry.key.transform(self).as(Crystal::ASTNode),
            entry.value.transform(self).as(Crystal::ASTNode))
        end
        node
      end

      # Never cross a scope boundary: constants inside a module, class or method
      # belong to that scope, and hoisting them out would move them to the file
      # root -- which is exactly what happened before this guard existed.
      def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
        node
      end

      def transform(node : Crystal::ClassDef) : Crystal::ASTNode
        node
      end

      def transform(node : Crystal::Def) : Crystal::ASTNode
        node
      end

      def transform(node : Crystal::Call) : Crystal::ASTNode
        node.obj = node.obj.try(&.transform(self))
        node.args = node.args.map { |a| a.transform(self).as(Crystal::ASTNode) }
        node.block = node.block.try(&.transform(self).as(Crystal::Block))
        node
      end
    end
  end
end
