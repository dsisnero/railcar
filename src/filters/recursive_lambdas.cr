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
          # legal. The proc body then reads it through `not_nil!`.
          proc.def.body = rewrite_references(proc.def.body, [name])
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
      return true if node.is_a?(Crystal::Var) && node.as(Crystal::Var).name == name

      case node
      when Crystal::ProcLiteral
        references?(node.as(Crystal::ProcLiteral).def.body, name)
      when Crystal::Expressions
        found = node.as(Crystal::Expressions).expressions.any? { |e| references?(e, name) }
      when Crystal::Call
        call = node.as(Crystal::Call)
        found = references?(call.obj, name) ||
                call.args.any? { |a| references?(a, name) } ||
                references?(call.block.try(&.body), name)
      when Crystal::Assign
        found = references?(node.as(Crystal::Assign).value, name)
      when Crystal::If, Crystal::Unless
        n = node
        found = references?(n.cond, name) || references?(n.then, name) || references?(n.else, name)
      when Crystal::Block
        references?(node.as(Crystal::Block).body, name)
      else
        false
      end
    end

    # Replace every read of a now-Nilable variable with `.not_nil!`.
    private def rewrite_references(node : Crystal::ASTNode, names : Array(String)) : Crystal::ASTNode
      case node
      when Crystal::Var
        var = node.as(Crystal::Var)
        return Crystal::Call.new(Crystal::Var.new(var.name), "not_nil!") if names.includes?(var.name)
        node
      when Crystal::Expressions
        exps = node.as(Crystal::Expressions)
        exps.expressions = exps.expressions.map { |e| rewrite_references(e, names).as(Crystal::ASTNode) }
        node
      when Crystal::Call
        call = node.as(Crystal::Call)
        call.obj = call.obj.try { |o| rewrite_references(o, names) }
        call.args = call.args.map { |a| rewrite_references(a, names).as(Crystal::ASTNode) }
        call.block = call.block.try { |b| rewrite_references(b, names).as(Crystal::Block) }
        node
      when Crystal::Assign
        assign = node.as(Crystal::Assign)
        assign.value = rewrite_references(assign.value, names)
        node
      when Crystal::Block
        block = node.as(Crystal::Block)
        block.body = rewrite_references(block.body, names)
        node
      when Crystal::If, Crystal::Unless
        n = node
        n.then = rewrite_references(n.then, names)
        n.else = rewrite_references(n.else, names)
        node
      else
        node
      end
    end
  end
end
