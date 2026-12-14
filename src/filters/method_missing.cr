# Filter: translate Ruby's method_missing into Crystal's macro hook.
#
# Ruby's method_missing is a runtime fallback that receives a Symbol name, an
# Array of arguments and a block. Crystal has a compile-time hook of the same
# name that receives the call's AST, which is a different thing -- but it can be
# used to reconstruct the Ruby shape per call site:
#
#   macro method_missing(call)
#     __railcar_missing({{call.name.stringify}}, {{call.args.splat}})
#   end
#
#   private def __railcar_missing(sym : String, *args)
#     args = args.to_a          # Array of the union of actual argument types
#     ...original body...
#   end
#
# The macro expands at each call site, so the helper is instantiated with the
# real argument types -- no dynamic value type is needed, and `args.shift` and
# friends work because the body receives an Array.
#
# Two known gaps, both marked rather than silently wrong:
#
#   - the name arrives as a String, not a Symbol. Interpolation, to_s and
#     comparison against strings work; `sym == :foo` does not.
#   - a block passed to the missing method cannot be forwarded through the
#     macro, so block-dependent bodies will not behave as in Ruby.
#
# The body is re-parsed from generated source rather than built node by node:
# a macro body is `{{...}}` syntax, and constructing MacroExpression nodes by
# hand is far more fragile than parsing the four lines that need it.

require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class MethodMissing < Crystal::Transformer
    def transform(node : Crystal::Def) : Crystal::ASTNode
      return node unless node.name == "method_missing" && node.receiver.nil?

      body = node.body.transform(self)
      build(node, body)
    end

    private def build(node : Crystal::Def, body : Crystal::ASTNode) : Crystal::ASTNode
      # The Ruby parameter names must survive: the body refers to them.
      name = node.args.first?.try(&.name) || "name"
      rest = node.splat_index ? node.args[node.splat_index.not_nil!].name : "args"
      rest = "args" if rest.empty?

      source = String.build do |io|
        io << "macro method_missing(call)\n"
        io << "  __railcar_missing({{call.name.stringify}}, {{call.args.splat}})\n"
        io << "end\n\n"
        io << "private def __railcar_missing(#{name} : String, *#{rest})\n"
        io << "  #{rest} = #{rest}.to_a\n"
        io << "  " << body.to_s.gsub('\n', "\n  ") << "\n"
        io << "end\n"
      end

      begin
        parsed = Crystal::Parser.parse(source)
        loc = node.location
        file = loc.try(&.filename).try(&.to_s) || ""
        note = Notes.record("MethodMissingMacro", file,
          loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
        Notes.tag(parsed, note)
        parsed
      rescue
        # Re-parsing must never take the transpile down; leave a marked stub.
        note = Notes.record("MethodMissingMacro", "", 0, 0)
        result = Crystal::Nop.new
        Notes.tag(result, note)
        result
      end
    end
  end
end
