# Filter: hoist type declarations out of conditionals.
#
# Ruby happily guards a class or module declaration with a condition, usually for
# version compatibility:
#
#   if String.method_defined?(:encode)
#     module Builder
#       module XChar
#         ...
#
# Crystal cannot: "can't declare module dynamically". Types and methods must
# exist statically, so the condition has to go. The same applies to a `def`
# guarded by an `if`, which is how these compatibility shims usually continue.
#
# The branch that declares types is emitted unconditionally, which is what those
# compatibility guards almost always mean in practice. The rewrite is marked,
# because dropping a condition is a semantic decision.

require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class ConditionalTypes < Crystal::Transformer
    def transform(node : Crystal::If) : Crystal::ASTNode
      then_has = declares_type?(node.then)
      else_has = declares_type?(node.else)
      return node unless then_has || else_has

      node.then = node.then.transform(self)
      node.else = node.else.transform(self)

      mark(node)
      then_has ? node.then : node.else
    end

    def transform(node : Crystal::Unless) : Crystal::ASTNode
      then_has = declares_type?(node.then)
      else_has = declares_type?(node.else)
      return node unless then_has || else_has

      node.then = node.then.transform(self)
      node.else = node.else.transform(self)

      mark(node)
      then_has ? node.then : node.else
    end

    private def declares_type?(node : Crystal::ASTNode?) : Bool
      return false unless node
      case node
      when Crystal::ClassDef, Crystal::ModuleDef, Crystal::Def
        true
      when Crystal::Expressions
        node.as(Crystal::Expressions).expressions.any? { |e| declares_type?(e) }
      else
        false
      end
    end

    private def mark(node : Crystal::ASTNode) : Nil
      loc = node.location
      file = loc.try(&.filename).try(&.to_s) || ""
      note = Notes.record("ConditionalType", file,
        loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
      Notes.tag(node, note)
    end
  end
end
