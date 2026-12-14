# Filter: turn Ruby lambdas/procs into Crystal ProcLiterals and type params.
#
# Ruby's `lambda { ... }` and `proc { ... }` are ordinary Kernel calls, while
# Crystal has no such methods: a Proc is written `->(...) { ... }`. Ruby's
# `->(x) { ... }` already translates to a ProcLiteral, but Crystal requires
# every Proc parameter to have a type, which Ruby leaves out.
#
# Parameters are typed from how the body uses them (same shallow hints as the
# recursive-lambda lowering), and fall back to Int32 with a marker when there
# is no evidence. Recursive lambdas are handled before this pass, which can
# also use call-site types; restrictions already present are kept.

require "compiler/crystal/syntax"
require "./types"
require "../generator/translation_notes"

module Railcar
  class ProcLiterals < Crystal::Transformer
    def transform(node : Crystal::ProcLiteral) : Crystal::ASTNode
      node.def.args.map! { |arg| annotate(arg, node.def.body).as(Crystal::Arg) }
      node.def.body = node.def.body.transform(self)
      node
    end

    def transform(node : Crystal::Call) : Crystal::ASTNode
      if node.obj.nil? && node.name.in?("lambda", "proc") &&
         node.args.empty? && (block = node.block)
        args = block.args.map { |var| Crystal::Arg.new(var.name) }
        definition = Crystal::Def.new("->", args, body: block.body)
        literal = Crystal::ProcLiteral.new(definition)
        literal.location = node.location
        definition.args.map! { |arg| annotate(arg, definition.body).as(Crystal::Arg) }
        definition.body = definition.body.transform(self)
        return literal
      end

      node.obj = node.obj.try(&.transform(self))
      node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))
      node.named_args = node.named_args.try(&.map { |na|
        Crystal::NamedArgument.new(na.name, na.value.transform(self)).as(Crystal::NamedArgument)
      })
      node.block = node.block.try(&.transform(self).as(Crystal::Block))
      node
    end

    private def annotate(arg : Crystal::Arg, body : Crystal::ASTNode) : Crystal::Arg
      return arg if arg.restriction || arg.name.empty?

      type = Types.hints_for(arg.name, body) || default_type(arg)
      arg.restriction = Crystal::Parser.parse(type).as(Crystal::ASTNode)
      arg
    end

    private def default_type(arg : Crystal::Arg) : String
      loc = arg.location
      file = loc.try(&.filename).try(&.to_s) || ""
      note = Notes.record("ProcParameterType", file,
        loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
      Notes.tag(arg, note)
      "Int32"
    end
  end
end
