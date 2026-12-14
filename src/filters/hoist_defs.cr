# Filter: move method definitions out of method bodies.
#
# Ruby defines methods at runtime, so a `def` inside a method is ordinary:
#
#   def setup
#     instance_eval("def greet; 'hi'; end")
#   end
#
# Once the eval'd source is translated inline, that becomes a `def` inside a
# `def`, which Crystal rejects ("can't declare def dynamically").
#
# Crystal requires methods to be declared in a type body, so the definition is
# moved up to the enclosing class. That is what `instance_eval` does to the
# object's class in Ruby; the difference is that the move happens at compile
# time and is unconditional.

require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class HoistDefs < Crystal::Transformer
    def transform(node : Crystal::ClassDef) : Crystal::ASTNode
      node.body = process(node.body)
      node
    end

    def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
      node.body = process(node.body)
      node
    end

    # A type body holding a single definition arrives unwrapped, not as an
    # Expressions -- a detail worth stating because an early return on
    # `as?(Expressions)` made this pass silently do nothing.
    private def process(raw : Crystal::ASTNode) : Crystal::ASTNode
      body = raw.is_a?(Crystal::Expressions) ?
        raw.as(Crystal::Expressions) : Crystal::Expressions.new([raw.as(Crystal::ASTNode)])

      hoisted = [] of Crystal::ASTNode
      body.expressions = body.expressions.map do |statement|
        statement.is_a?(Crystal::Def) ?
          extract(statement.as(Crystal::Def), hoisted) : statement
      end

      body.expressions = body.expressions + hoisted
      body.expressions.size == 1 ? body.expressions[0] : body
    end

    # Strips nested defs out of one method body, collecting them. Walks nested
    # Expressions too: a spliced eval body arrives wrapped, so the def is not
    # necessarily a direct statement.
    private def extract(method : Crystal::Def, hoisted : Array(Crystal::ASTNode)) : Crystal::ASTNode
      method.body = strip(method.body, hoisted)
      method
    end

    private def strip(node : Crystal::ASTNode, hoisted : Array(Crystal::ASTNode)) : Crystal::ASTNode
      STDERR.puts "  strip #{node.class.name.split("::").last}" if ENV["HD_DEBUG"]?
      case node
      when Crystal::Def
        hoisted << node
        mark(node)
        Crystal::Nop.new
      when Crystal::Expressions
        expressions = node.as(Crystal::Expressions)
        kept = [] of Crystal::ASTNode
        expressions.expressions.each do |statement|
          cleaned = strip(statement, hoisted)
          kept << cleaned unless cleaned.is_a?(Crystal::Nop)
        end
        kept.empty? ? Crystal::Nop.new : Crystal::Expressions.new(kept)
      else
        node
      end
    end

    private def mark(node : Crystal::ASTNode) : Nil
      loc = node.location
      file = loc.try(&.filename).try(&.to_s) || ""
      note = Notes.record("HoistedDef", file,
        loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
      Notes.tag(node, note)
    end
  end
end
