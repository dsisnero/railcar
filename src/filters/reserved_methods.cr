# Filter: handle methods Crystal reserves.
#
# Ruby lets a class define `nil?`:
#
#   def nil?
#     false
#   end
#
# Crystal treats `nil?` as a pseudo-method that cannot be redefined. When the
# Ruby definition returns `false` unconditionally -- which is the usual reason to
# write it, as builder does for its XmlBase -- dropping the definition is
# semantically exact: Crystal's built-in `nil?` already answers false for every
# non-nil object.
#
# Anything else is left in place and marked, because renaming the method would
# silently change what call sites mean, and that is worse than a compile error
# pointing at the definition.

require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class ReservedMethods < Crystal::Transformer
    RESERVED = %w[nil?]

    def transform(node : Crystal::Def) : Crystal::ASTNode
      return node unless RESERVED.includes?(node.name)

      if node.name == "nil?" && returns_false?(node.body)
        mark(node, "ReservedNilQuestion")
        return Crystal::Nop.new.as(Crystal::ASTNode)
      end

      mark(node, "ReservedMethod")
      node
    end

    private def returns_false?(body : Crystal::ASTNode) : Bool
      value = body
      # A single-statement body may arrive wrapped.
      if value.is_a?(Crystal::Expressions)
        expressions = value.as(Crystal::Expressions).expressions
        return false unless expressions.size == 1
        value = expressions.first
      end
      value.is_a?(Crystal::BoolLiteral) && !value.as(Crystal::BoolLiteral).value
    end

    private def mark(node : Crystal::Def, kind : String) : Nil
      loc = node.location
      file = loc.try(&.filename).try(&.to_s) || ""
      note = Notes.record(kind, file,
        loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
      Notes.tag(node, note)
    end
  end
end
