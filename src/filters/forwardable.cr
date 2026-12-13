# Filter: lower Ruby's Forwardable to Crystal's `delegate`.
#
# Ruby reaches for the Forwardable stdlib module to forward methods:
#
#   extend Forwardable
#   def_delegators :@border, :vertical, :horizontal
#
# Crystal has no Forwardable, but `Object` provides a `delegate` macro that does
# the same job, so this needs no shim and no runtime:
#
#   delegate vertical, horizontal, to: @border
#
# `extend Forwardable` itself disappears -- `delegate` is always available.
#
# Also handled: `def_delegator :@target, :method, :name`, which is Forwardable's
# renamed form. Crystal's delegate cannot rename, so the delegation is emitted
# and an `alias` supplies the new name.
#
# The same Crystal macro family has `forward_missing_to`, which is the closest
# thing the language has to `method_missing`. That is a different, larger job
# (builder's XML tag methods need it) and is not handled here.

require "compiler/crystal/syntax"

module Railcar
  class Forwardable < Crystal::Transformer
    FORWARDABLE = "Forwardable"

    # `extend Forwardable` / `include Forwardable` carry no meaning for Crystal.
    def transform(node : Crystal::Extend) : Crystal::ASTNode
      return Crystal::Nop.new if forwardable?(node.name)
      node
    end

    def transform(node : Crystal::Include) : Crystal::ASTNode
      return Crystal::Nop.new if forwardable?(node.name)
      node
    end

    def transform(node : Crystal::Call) : Crystal::ASTNode
      # Recurse first so nested definitions are lowered too.
      node.obj = node.obj.try(&.transform(self))
      node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))
      node.block = node.block.try(&.transform(self).as(Crystal::Block))

      return node unless node.obj.nil?

      case node.name
      when "def_delegators", "def_instance_delegators", "def_single_delegators"
        lower_delegators(node) || node
      when "def_delegator", "def_instance_delegator", "def_single_delegator"
        lower_delegator(node) || node
      else
        node
      end
    end

    private def forwardable?(name : Crystal::ASTNode) : Bool
      name.is_a?(Crystal::Path) && name.as(Crystal::Path).names.last == FORWARDABLE
    end

    # def_delegators :@border, :vertical, :horizontal
    #   => delegate vertical, horizontal, to: @border
    private def lower_delegators(node : Crystal::Call) : Crystal::ASTNode?
      return nil if node.args.size < 2
      target = symbol_expression(node.args[0]) || return nil

      methods = node.args[1..].compact_map do |arg|
        next unless arg.is_a?(Crystal::SymbolLiteral)
        Crystal::SymbolLiteral.new(strip_colon(arg.as(Crystal::SymbolLiteral).value)).as(Crystal::ASTNode)
      end
      return nil if methods.empty?

      Crystal::Call.new(nil, "delegate", methods, named_args: [
        Crystal::NamedArgument.new("to", target),
      ])
    end

    # def_delegator :@border, :vertical, :vert
    #   => delegate vertical, to: @border
    #      alias vert vertical
    private def lower_delegator(node : Crystal::Call) : Crystal::ASTNode?
      return nil if node.args.size < 2
      target = symbol_expression(node.args[0]) || return nil
      method = node.args[1].as?(Crystal::SymbolLiteral)
      return nil unless method
      method_name = strip_colon(method.value)

      delegate = Crystal::Call.new(nil, "delegate",
        [Crystal::SymbolLiteral.new(method_name).as(Crystal::ASTNode)],
        named_args: [Crystal::NamedArgument.new("to", target)])

      return delegate unless node.args.size >= 3

      renamed = node.args[2].as?(Crystal::SymbolLiteral)
      return delegate unless renamed
      new_name = strip_colon(renamed.value)
      return delegate if new_name == method_name

      Crystal::Expressions.new([
        delegate.as(Crystal::ASTNode),
        Crystal::Alias.new(Crystal::Path.new(new_name), Crystal::Path.new(method_name)).as(Crystal::ASTNode),
      ])
    end

    # `:@border` names an instance variable; `:border` names a local or method.
    private def symbol_expression(node : Crystal::ASTNode) : Crystal::ASTNode?
      symbol = node.as?(Crystal::SymbolLiteral)
      return nil unless symbol
      name = strip_colon(symbol.value)
      return nil if name.empty?

      if name.starts_with?('@')
        return Crystal::InstanceVar.new(name)
      end
      Crystal::Var.new(name)
    end

    private def strip_colon(value : String) : String
      value.starts_with?(':') ? value[1..] : value
    end
  end
end
