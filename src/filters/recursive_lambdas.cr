# Filter: make a self-referential lambda recursive.
#
# Ruby allows a lambda to call itself through the variable it is being assigned
# to, because the variable exists before the block ever runs:
#
#   resolve = lambda do |x|
#     resolve.call(x - 1)
#   end
#
# Crystal rejects that outright -- "can't use variable name 'resolve' inside
# assignment to variable 'resolve'" -- and there is no syntax that makes a local
# proc recursive.
#
# The lowering that does work is to split declaration from assignment and make
# the self-reference explicit:
#
#   resolve = nil
#   resolve = ->(x : Int32) { resolve.not_nil!.call(x - 1) }
#
# Because the variable is now Nilable, every other reference to it in the same
# scope also needs `not_nil!`, so surviving statements in the enclosing
# expression list are rewritten too.

require "compiler/crystal/syntax"
require "./types"
require "../generator/translation_notes"
require "../generator/prelude"

module Railcar
  class RecursiveLambdas < Crystal::Transformer
    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      statements = [] of Crystal::ASTNode
      nullable = [] of String

      # Argument types at the lambda's own call sites. This is the sound
      # source: the caller knows what it passes, even when the parameter does
      # not say. Gathered before rewriting so the shapes are still original.
      call_sites = {} of String => Array(Array(String?))
      node.expressions.each { |statement| gather_calls(statement, call_sites) }

      node.expressions.each do |statement|
        if (assign = statement.as?(Crystal::Assign)) &&
           (name = recursive_lambda_target(assign)) &&
           (proc = as_proc_literal(assign.value))
          nullable << name unless nullable.includes?(name)

          # Declare first, assign second: that is what makes the self-reference
          # legal. The proc body then reads it through `not_nil!`. Earlier
          # lambdas are Nilable too, and this one may call them.
          proc.def.body = rewrite_references(proc.def.body, nullable)
          annotate_params(name, proc, call_sites[name]? || [] of Array(String?))
          statements << Crystal::Assign.new(Crystal::Var.new(name), Crystal::NilLiteral.new)
          statements << Crystal::Assign.new(Crystal::Var.new(name), proc)
          next
        end

        transformed = statement.transform(self)
        transformed = rewrite_references(transformed, nullable) unless nullable.empty?
        statements << transformed
      end

      Crystal::Expressions.new(statements)
    end

    # Types for each Proc parameter, cheapest source first:
    #   1. the call sites -- sound, since the caller passes concrete types
    #   2. how the body uses it -- a heuristic, but usually decisive
    #   3. Int32 -- a marked default, because Crystal refuses an untyped Proc
    #      parameter and stopping here would help nothing
    private def annotate_params(name : String, proc : Crystal::ProcLiteral,
                                sites : Array(Array(String?))) : Nil
      ProcParameters.rename_placeholders(proc.def.args)
      proc.def.args.each_with_index do |arg, index|
        next unless arg.restriction.nil?
        next if arg.name.empty?

        type = call_site_type(sites, index) ||
               Types.hints_for(arg.name, proc.def.body) ||
               default_param_type(arg, proc, index)

        arg.restriction = Crystal::Parser.parse(type).as(Crystal::ASTNode)
      end
    end

    private def call_site_type(sites : Array(Array(String?)), index : Int32) : String?
      types = sites.compact_map { |args| args[index]? }.uniq
      types.size == 1 ? types.first : nil
    end

    # Int32 is the safest guess for the arithmetic-and-index parameters Ruby
    # lambdas usually take, and it is marked so it stays countable.
    private def default_param_type(arg : Crystal::Arg, proc : Crystal::ProcLiteral,
                                   index : Int32) : String
      loc = proc.location
      file = loc.try(&.filename).try(&.to_s) || ""
      note = Notes.record("ProcParameterType", file,
        loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
      Notes.tag(arg, note)
      "Int32"
    end

    private def gather_calls(node : Crystal::ASTNode?, into : Hash(String, Array(Array(String?)))) : Nil
      return unless node

      case node
      when Crystal::Call
        call = node
        if call.obj.is_a?(Crystal::Var) &&
           (call.name == "call" || call.name == "[]") &&
           !call.args.empty?
          name = call.obj.as(Crystal::Var).name
          (into[name] ||= [] of Array(String?)) << call.args.map { |a| Types.infer(a) }
        end
        gather_calls(call.obj, into)
        call.args.each { |a| gather_calls(a, into) }
        gather_calls(call.block.try(&.body), into)
      when Crystal::Expressions
        node.expressions.each { |e| gather_calls(e, into) }
      when Crystal::Assign
        gather_calls(node.value, into)
      when Crystal::If, Crystal::Unless
        gather_calls(node.then, into); gather_calls(node.else, into)
      when Crystal::Block
        gather_calls(node.body, into)
      when Crystal::VisibilityModifier
        gather_calls(node.exp, into)
      end
    end

    # Ruby spells a lambda two ways, and only one of them is a ProcLiteral by
    # the time it reaches here: `->(){}` is a LambdaNode, but `lambda do ... end`
    # is an ordinary call with a block.
    private def as_proc_literal(node : Crystal::ASTNode) : Crystal::ProcLiteral?
      case node
      when Crystal::ProcLiteral
        node
      when Crystal::Call
        call = node
        return unless call.obj.nil? && (call.name == "lambda" || call.name == "proc")
        block = call.block
        return unless block
        args = block.args.map { |arg| Crystal::Arg.new(arg.name) }
        Crystal::ProcLiteral.new(Crystal::Def.new("->", args, body: block.body))
      end
    end

    # `name = ->(...) { ... name ... }`
    private def recursive_lambda_target(assign : Crystal::Assign) : String?
      return unless assign.target.is_a?(Crystal::Var)
      name = assign.target.as(Crystal::Var).name
      proc = as_proc_literal(assign.value)
      return unless proc
      references?(proc, name) ? name : nil
    end

    private def references?(node : Crystal::ASTNode?, name : String) : Bool
      return false unless node

      finder = VarFinder.new(name)
      node.accept(finder)
      finder.found?
    end

    # The reference can be anywhere -- inside `&&`, inside a nested block,
    # under a case -- so the search walks the whole AST rather than listing
    # node types and quietly missing the one that matters. Kramdown's
    # `only_phrasing_content` hid inside `(a || b) && rec.call(cc)`, which an
    # AndNode the hand-written walker did not know about made invisible.
    private class VarFinder < Crystal::Visitor
      getter? found = false

      def initialize(@name : String)
      end

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Var)
        @found = true if node.name == @name
        true
      end
    end

    # Replace every read of a now-Nilable variable with `.not_nil!`. A
    # Transformer walks every node type, which the old hand-written walker did
    # not: it silently skipped `&&`/`||`, so a call inside a condition never got
    # its `not_nil!`. Assignment targets are left alone -- they are being
    # written, not read.
    private def rewrite_references(node : Crystal::ASTNode, names : Array(String)) : Crystal::ASTNode
      node.transform(ReferenceRewriter.new(names))
    end

    private class ReferenceRewriter < Crystal::Transformer
      def initialize(@names : Array(String))
      end

      def transform(node : Crystal::Var) : Crystal::ASTNode
        return Crystal::Call.new(Crystal::Var.new(node.name), "not_nil!") if @names.includes?(node.name)
        node
      end

      def transform(node : Crystal::Assign) : Crystal::ASTNode
        node.value = node.value.transform(self)
        node.target = node.target.transform(self) unless node.target.is_a?(Crystal::Var)
        node
      end
    end
  end
end
