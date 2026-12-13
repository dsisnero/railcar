# Filter: turn untranslatable method bodies into explicit runtime failures.
#
# Some Ruby cannot be translated at all -- `send`, `define_method`,
# `instance_variable_set`. Emitting them as written means the *whole program*
# fails to compile, so a single untranslatable method anywhere blocks every
# other method from running.
#
# Instead, a method whose body contains an untranslatable construct keeps its
# signature and becomes a stub that raises when called:
#
#   def on_change(attr)
#     raise "railcar: cannot translate DynamicDispatch (style.rb:262)"
#   end
#
# Nothing is hidden: the marker is carried onto the raise, so the reason is in
# the generated source at the exact method. What changes is the blast radius --
# one method fails at runtime instead of the build failing for everything.

require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class UnsupportedStubs < Crystal::Transformer
    UNSUPPORTED = %w[DynamicDispatch RuntimeMetaprogramming]

    def transform(node : Crystal::Def) : Crystal::ASTNode
      node.body = node.body.transform(self)

      if note = find_unsupported(node.body)
        message = "railcar: cannot translate #{note.marker} (#{note.file}:#{note.line})"
        raise_node = Crystal::Call.new(nil, "raise",
          [Crystal::StringLiteral.new(message).as(Crystal::ASTNode)])
        Notes.tag(raise_node, note)
        node.body = raise_node
      end

      node
    end

    private def find_unsupported(node : Crystal::ASTNode?) : Notes::Note?
      return nil unless node

      notes = Notes.notes_for(node)
      found = notes.find { |note| UNSUPPORTED.includes?(note.node_type) }
      return found if found

      case node
      when Crystal::Expressions
        node.expressions.each do |e|
          result = find_unsupported(e)
          return result if result
        end
      when Crystal::Call
        result = find_unsupported(node.obj) || find_unsupported(node.block.try(&.body))
        return result if result
        node.args.each do |a|
          found_arg = find_unsupported(a)
          return found_arg if found_arg
        end
      when Crystal::Assign
        return find_unsupported(node.value)
      when Crystal::If, Crystal::Unless
        return find_unsupported(node.then) || find_unsupported(node.else)
      when Crystal::While, Crystal::Until
        return find_unsupported(node.body)
      when Crystal::Block
        return find_unsupported(node.body)
      end

      nil
    end
  end
end
