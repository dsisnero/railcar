# Filter: Ruby core-API method names that Crystal spells differently.
#
# This is the Crystal arm of what used to be the table-driven MethodMap. It is
# deliberately not a general Ruby-stdlib compatibility layer: Crystal's stdlib
# already covers a large share of Ruby's core API under the same names. This
# table exists only for the places where the *name* differs but the semantics
# line up, so the emitted code stays idiomatic and needs no runtime shim.
#
# Add a row when the conformance harness reports a compile error of the form
# "undefined method 'x' for <core type>". Methods where Crystal's same-named
# method has *different semantics* do not belong here -- those need a shim, or
# a lowering pass, and must be recorded as a known divergence.
#
#   .length  → .size
#
# Semantics check: Crystal's String#size counts characters, exactly like
# Ruby's String#length (verified for ASCII, Latin-1, CJK and emoji in
# conformance/cases/240_string_length_multibyte.rb). Array#size is likewise
# the element count. So this rename is exact, not an approximation -- but it
# stays pinned by that case so any future drift shows up.

require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class RubyMethods < Crystal::Transformer
    # Ruby method name → Crystal method name, for calls with no arguments.
    #
    # Caveat: these are renames by name only, applied without receiver type
    # information. `include?` → `includes?` holds for String, Array, Range and
    # Enumerable, but not for Hash (Ruby's Hash#include? tests keys, and
    # Crystal's Hash spells that `has_key?`). Disambiguating needs the typed
    # AST, which is what the semantic layer is for.
    RENAMES = {
      # Ruby's attribute macros have direct Crystal macro equivalents.
      "attr_reader"   => "getter",
      "attr_accessor" => "property",
      "attr_writer"   => "setter",
      "length"      => "size",
      "include?"    => "includes?",
      "start_with?" => "starts_with?",
      "end_with?"   => "ends_with?",
    }

    ATTRIBUTES = %w[attr_reader attr_accessor attr_writer]

    def transform(node : Crystal::Call) : Crystal::ASTNode
      attribute = ATTRIBUTES.includes?(node.name)
      if replacement = RENAMES[node.name]?
        node.name = replacement
      end

      node.obj = node.obj.try(&.transform(self))
      node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))
      node.named_args = node.named_args.try(&.map { |na|
        Crystal::NamedArgument.new(na.name, na.value.transform(self)).as(Crystal::NamedArgument)
      })
      node.block = node.block.try(&.transform(self).as(Crystal::Block))

      # Crystal's property/getter macros declare the instance variable but do
      # not type it: the type has to be inferable from an assignment somewhere.
      # A class that only ever assigns through the setter leaves it
      # unprovable, so every attribute translation is flagged for review.
      if attribute
        loc = node.location
        file = loc.try(&.filename).try(&.to_s) || ""
        note = Notes.record("AttributeType", file,
          loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
        Notes.tag(node, note)
      end

      node
    end
  end
end
