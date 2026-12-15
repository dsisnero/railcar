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
  # Crystal rejects `_` as a Proc parameter name once it has a type
  # restriction ("expecting token '->', not ':'"), so Ruby's ignored
  # parameters need a unique ordinary name when the Proc is lowered.
  module ProcParameters
    def self.rename_placeholders(args : Array(Crystal::Arg)) : Nil
      taken = args.map(&.name).to_set
      index = 0
      args.each do |arg|
        next unless arg.name == "_"
        loop do
          index += 1
          candidate = "_unused_#{index}"
          next if taken.includes?(candidate)
          previous = arg.name
          arg.name = candidate
          # Arg carries the original spelling separately; leaving it as "_"
          # prints as `"_" _unused_1 : Int32`, which is not valid syntax.
          arg.external_name = candidate if arg.external_name == previous
          taken << candidate
          break
        end
      end
    end
  end

  class ProcLiterals < Crystal::Transformer
    @method_owners = {} of String => Set(String)
    @scanned = false

    # Collect which class defines each method name. When a lambda parameter
    # has no type hint but the body does `param.send(:literal_name, ...)` (or
    # `param.literal_name`), and only one class defines that method, the
    # parameter is an instance of that class.
    private class MethodOwnerCollector < Crystal::Visitor
      getter owners = {} of String => Set(String)
      @namespace = [] of String

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::ClassDef)
        @namespace.concat(node.name.names)
        true
      end

      def end_visit(node : Crystal::ClassDef)
        @namespace.pop(node.name.names.size)
      end

      def visit(node : Crystal::ModuleDef)
        @namespace.concat(node.name.names)
        true
      end

      def end_visit(node : Crystal::ModuleDef)
        @namespace.pop(node.name.names.size)
      end

      def visit(node : Crystal::Def)
        return true if @namespace.empty?
        (@owners[node.name] ||= Set(String).new) << @namespace.join("::")
        true
      end
    end

    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      unless @scanned
        @scanned = true
        collector = MethodOwnerCollector.new
        node.accept(collector)
        @method_owners = collector.owners
      end
      super
    end

    def transform(node : Crystal::ProcLiteral) : Crystal::ASTNode
      ProcParameters.rename_placeholders(node.def.args)
      node.def.args.map! { |arg| annotate(arg, node.def.body).as(Crystal::Arg) }
      node.def.body = node.def.body.transform(self)
      node
    end

    def transform(node : Crystal::Call) : Crystal::ASTNode
      if node.obj.nil? && node.name.in?("lambda", "proc") &&
         node.args.empty? && (block = node.block)
        args = block.args.map { |var| Crystal::Arg.new(var.name) }
        ProcParameters.rename_placeholders(args)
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

      type = Types.hints_for(arg.name, body) ||
             infer_owner_type(arg.name, body) ||
             default_type(arg)
      arg.restriction = Crystal::Parser.parse(type).as(Crystal::ASTNode)
      arg
    end

    # Find a method call on the lambda parameter and use the defining class
    # when the method name identifies exactly one class in the program.
    private def infer_owner_type(name : String, body : Crystal::ASTNode) : String?
      finder = ParamCallFinder.new(name)
      body.accept(finder)
      found = Set(String).new
      finder.method_names.each do |method_name|
        owners = @method_owners[method_name]?
        next unless owners
        found.concat(owners)
      end
      return nil if found.empty? || found.size > 4
      found.to_a.sort.map { |owner| "::#{owner}" }.join(" | ")
    end

    private class ParamCallFinder < Crystal::Visitor
      getter method_names = Set(String).new

      def initialize(@param : String)
      end

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Call)
        if (obj = node.obj).is_a?(Crystal::Var) &&
           obj.as(Crystal::Var).name == @param
          if node.name.in?("send", "__send__", "public_send") &&
             (first = node.args.first?).is_a?(Crystal::SymbolLiteral)
            @method_names << first.as(Crystal::SymbolLiteral).value.lchop(':')
          elsif node.name == "try" && (block = node.block) &&
                block.args.size == 1 && !block.args[0].name.empty?
            inner = ParamCallFinder.new(block.args[0].name)
            block.body.accept(inner)
            @method_names.concat(inner.method_names)
          else
            @method_names << node.name
          end
        end
        true
      end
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
