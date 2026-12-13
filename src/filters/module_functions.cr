# Filter: lower Ruby's `module_function` to Crystal's `extend self`.
#
# Ruby utility modules name methods that should be callable both as module
# methods and as private instance methods:
#
#   module Util
#     module_function
#     def ansi_escape(text); ...; end
#   end
#
#   Util.ansi_escape("x")
#
# Crystal has no module_function; the equivalent is `extend self`, which makes
# the module's own instance methods callable on the module. The semantics are
# close enough for a port: the module-method half is what callers use, and the
# private-instance half rarely has callers at all.
#
# `module_function` with an explicit list (`module_function :a, :b`) only marks
# named methods. `extend self` marks all of them, which is slightly broader but
# never breaks a caller that worked in Ruby.

require "compiler/crystal/syntax"

module Railcar
  class ModuleFunctions < Crystal::Transformer
    def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
      needs_extend = contains_module_function?(node.body)
      node.body = node.body.transform(self)

      if needs_extend && node.body.is_a?(Crystal::Expressions)
        body = node.body.as(Crystal::Expressions)
        unless body.expressions.any? { |e| e.is_a?(Crystal::Extend) }
          body.expressions = [
            Crystal::Extend.new(Crystal::Var.new("self")).as(Crystal::ASTNode),
          ] + body.expressions
        end
      end

      node
    end

    def transform(node : Crystal::Call) : Crystal::ASTNode
      return Crystal::Nop.new if node.name == "module_function" && node.obj.nil?

      node.obj = node.obj.try(&.transform(self))
      node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))
      node.block = node.block.try(&.transform(self).as(Crystal::Block))
      node
    end

    private def contains_module_function?(node : Crystal::ASTNode?) : Bool
      return false unless node
      case node
      when Crystal::Call
        return true if node.name == "module_function" && node.obj.nil?
        contains_module_function?(node.block.try(&.body))
      when Crystal::Expressions
        node.expressions.any? { |e| contains_module_function?(e) }
      else
        false
      end
    end
  end
end
