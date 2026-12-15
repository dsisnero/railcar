# Filter: lower Ruby's in-place String append.
#
# Ruby's `<<` is how Ruby code builds strings:
#
#   out = ""
#   lines.each { |line| out << line }
#
# On Crystal 1.22 that does not compile. `String` is immutable there: the
# mutating half of its API (`<<`, `concat`, `gsub!`, `[]=`) is gone, and
# `io << x` survives only because it is `IO#<<`. So the append has to become an
# assignment:
#
#   out = out + line
#
# The rename cannot be applied blindly, because Ruby's `<<` is also
# `Array#<<`, which Crystal still has and which must stay a mutation. The
# decision therefore rests on evidence about the receiver, cheapest first:
#
#   1. a `String` parameter restriction
#   2. a local variable whose every reachable assignment is a String
#   3. an instance variable whose every assignment in the class is a String
#   4. a receiver expression Crystal's own type rules make a String
#      (`" " * indent`, `str.strip`, a String literal)
#
# Anything else is left alone: an Array append keeps working, and an unknown
# receiver fails loudly at compile time instead of being guessed at.
#
# The one divergence the rewrite introduces is aliasing. Ruby's `<<` mutates the
# string every reference sees; reassignment does not. Those rewrites carry a
# marker, because whether an alias exists is not something a translator can
# know.
#
# Every override recurses explicitly rather than calling `previous_def`: this
# class is reached through a virtual `ASTNode+` dispatch, and `previous_def`
# inside an overload selected by that dispatch does not resolve.

require "compiler/crystal/syntax"
require "./types"
require "../generator/translation_notes"

module Railcar
  class StringAppend < Crystal::Transformer
    @local_strings = Set(String).new
    @ivar_strings = Set(String).new

    # A `<<` whose receiver is a known String becomes an assignment; a `<<`
    # whose receiver is merely a String expression keeps the value and drops
    # the mutation, which is exact because the original was a temporary.
    STRING_BANG_METHODS = Set{
      "lstrip!", "rstrip!", "strip!", "chomp!", "chop!",
      "upcase!", "downcase!", "capitalize!", "swapcase!",
    }

    ARRAY_BANG_METHODS = Set{
      "flatten!", "compact!", "uniq!", "reverse!", "sort!", "shuffle!", "rotate!",
    }

    def transform(node : Crystal::Call) : Crystal::ASTNode
      if node.name == "<<" && node.args.size == 1
        if lowered = lower_append(node)
          return lowered
        end
      end
      if STRING_BANG_METHODS.includes?(node.name) && node.args.empty? &&
         node.named_args.nil? && node.block.nil? &&
         (var = node.obj).is_a?(Crystal::Var)
        return rewrite_mutation(node, var.as(Crystal::Var), "StringMutation")
      end
      if ARRAY_BANG_METHODS.includes?(node.name) && node.args.empty? &&
         node.named_args.nil? && node.block.nil?
        if (target = node.obj).is_a?(Crystal::Var) || target.is_a?(Crystal::InstanceVar)
          return rewrite_mutation(node, target, "ArrayMutation")
        end
      end
      recurse_call(node)
    end

    private def rewrite_mutation(call : Crystal::Call, target : Crystal::ASTNode,
                                 note_type : String) : Crystal::ASTNode
      replacement = Crystal::Call.new(target.clone, call.name.chomp('!'))
      replacement.location = call.location
      assignment = Crystal::Assign.new(target.clone, replacement).at(call.location)
      loc = call.location
      note = Notes.record(note_type, loc.try(&.filename).try(&.to_s) || "",
        loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
      Notes.tag(assignment, note)
      assignment
    end

    def transform(node : Crystal::Assign) : Crystal::ASTNode
      node.target = node.target.transform(self)
      node.value = node.value.transform(self)
      if (var = node.target.as?(Crystal::Var))
        track(var.name, string_value?(node.value))
      end
      node
    end

    def transform(node : Crystal::OpAssign) : Crystal::ASTNode
      node.target = node.target.transform(self)
      node.value = node.value.transform(self)
      if (var = node.target.as?(Crystal::Var))
        # Only `+=` can keep a String a String; anything else leaves the name
        # holding something this pass knows nothing about.
        keeps = node.op == "+" && string_value?(node.value)
        track(var.name, keeps)
      end
      node
    end

    # Locals do not cross method boundaries. Parameters with a String
    # restriction are evidence; nothing else about the caller is.
    def transform(node : Crystal::Def) : Crystal::ASTNode
      outer = @local_strings
      @local_strings = Set(String).new
      node.args.each do |arg|
        restriction = arg.restriction
        if restriction.is_a?(Crystal::Path) &&
           restriction.as(Crystal::Path).names.last == "String" && !arg.name.empty?
          @local_strings << arg.name
        end
      end

      node.args.map! { |arg| arg.transform(self).as(Crystal::Arg) }
      node.body = node.body.transform(self)
      node.receiver = node.receiver.try(&.transform(self))
      node.double_splat = node.double_splat.try(&.transform(self))
      node.block_arg = node.block_arg.try(&.transform(self))

      @local_strings = outer
      node
    end

    # An instance variable is known-String when every assignment in the class
    # says so -- the reader in one method is usually written in another.
    def transform(node : Crystal::ClassDef) : Crystal::ASTNode
      outer = @ivar_strings
      @ivar_strings = string_ivars(node.body)
      node.body = node.body.transform(self)
      node.superclass = node.superclass.try(&.transform(self))
      @ivar_strings = outer
      node
    end

    def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
      outer = @ivar_strings
      @ivar_strings = string_ivars(node.body)
      node.body = node.body.transform(self)
      @ivar_strings = outer
      node
    end

    def transform(node : Crystal::If) : Crystal::ASTNode
      node.cond = node.cond.transform(self)
      node.then, node.else, @local_strings = transform_branches(node.then, node.else)
      node
    end

    def transform(node : Crystal::Unless) : Crystal::ASTNode
      node.cond = node.cond.transform(self)
      node.then, node.else, @local_strings = transform_branches(node.then, node.else)
      node
    end

    # A loop body may run zero times, so only what was already known survives.
    def transform(node : Crystal::While) : Crystal::ASTNode
      node.cond = node.cond.transform(self)
      pre = @local_strings.dup
      node.body = node.body.transform(self)
      @local_strings = pre & @local_strings
      node
    end

    def transform(node : Crystal::Until) : Crystal::ASTNode
      node.cond = node.cond.transform(self)
      pre = @local_strings.dup
      node.body = node.body.transform(self)
      @local_strings = pre & @local_strings
      node
    end

    # Every arm is a separate path. Walking them one after another would let the
    # last arm's assignments decide what the first arm's code sees.
    def transform(node : Crystal::Case) : Crystal::ASTNode
      node.cond = node.cond.try(&.transform(self))
      pre = @local_strings.dup
      states = [] of Set(String)
      node.whens.each do |when_node|
        when_node.conds = when_node.conds.map { |c| c.transform(self).as(Crystal::ASTNode) }
        @local_strings = pre.dup
        when_node.body = when_node.body.transform(self)
        states << @local_strings.dup
      end
      @local_strings = pre.dup
      if else_node = node.else
        node.else = else_node.transform(self)
        states << @local_strings.dup
      else
        states << pre.dup
      end
      @local_strings = states.reduce { |a, b| a & b }
      node
    end

    # A block is the accumulator idiom (`out = ""` ... `each { |x| out << x }`),
    # and Crystal blocks really do assign the enclosing local, so tracking
    # inside is both necessary and correct. The block may run zero times, so the
    # state after it is the intersection with the state before it.
    def transform(node : Crystal::Block) : Crystal::ASTNode
      pre = @local_strings.dup
      node.args.map! { |arg| arg.transform(self).as(Crystal::Var) }
      node.body = node.body.transform(self)
      @local_strings = pre & @local_strings
      node
    end

    private def recurse_call(node : Crystal::Call) : Crystal::ASTNode
      node.obj = node.obj.try(&.transform(self))
      node.args.map! { |arg| arg.transform(self).as(Crystal::ASTNode) }
      node.block = node.block.try(&.transform(self).as(Crystal::Block))
      node.block_arg = node.block_arg.try(&.transform(self))
      if named = node.named_args
        named.map! { |arg| arg.transform(self).as(Crystal::NamedArgument) }
      end
      node
    end

    # Both arms start from the same state. Afterwards a name is still known to
    # be a String only if every path agrees, including the path that skips the
    # branch -- which is what an `else` of Nop means.
    private def transform_branches(then_node : Crystal::ASTNode,
                                   else_node : Crystal::ASTNode)
      pre = @local_strings.dup
      @local_strings = pre.dup
      taken_then = then_node.transform(self)
      after_then = @local_strings.dup
      @local_strings = pre.dup
      taken_else = else_node.transform(self)
      after = else_node.is_a?(Crystal::Nop) ? (after_then & pre) : (after_then & @local_strings)
      {taken_then, taken_else, after}
    end

    private def track(name : String, is_string : Bool) : Nil
      if is_string
        @local_strings << name
      else
        @local_strings.delete(name)
      end
    end

    # Instance variables whose every assignment in this type produces a String.
    # One assignment that cannot be shown to be a String disqualifies it: this
    # is evidence, and evidence that disagrees is not evidence.
    private def string_ivars(body : Crystal::ASTNode?) : Set(String)
      seen = Hash(String, Array(String?)).new
      collect_ivar_assignments(body, seen)
      seen.select { |_, types| !types.empty? && types.all? { |t| t == "String" } }.keys.to_set
    end

    private def collect_ivar_assignments(node : Crystal::ASTNode?,
                                         into : Hash(String, Array(String?))) : Nil
      return unless node

      case node
      when Crystal::Assign
        if (ivar = node.target.as?(Crystal::InstanceVar))
          (into[ivar.name] ||= [] of String?) << Types.infer(node.value)
        end
        collect_ivar_assignments(node.value, into)
      when Crystal::OpAssign
        if (ivar = node.target.as?(Crystal::InstanceVar))
          # `@x ||= ""` keeps a String a String; anything else says nothing
          # simple about the final type, so it counts as disagreement.
          keeps = node.op == "||" && Types.infer(node.value) == "String"
          (into[ivar.name] ||= [] of String?) << nil unless keeps
        end
        collect_ivar_assignments(node.value, into)
      when Crystal::Expressions
        node.expressions.each { |e| collect_ivar_assignments(e, into) }
      when Crystal::Def
        collect_ivar_assignments(node.body, into)
      when Crystal::If, Crystal::Unless
        collect_ivar_assignments(node.then, into)
        collect_ivar_assignments(node.else, into)
      when Crystal::While, Crystal::Until, Crystal::Block, Crystal::ExceptionHandler
        collect_ivar_assignments(node.body, into)
      when Crystal::Case
        node.whens.each { |w| collect_ivar_assignments(w.body, into) }
        collect_ivar_assignments(node.else, into)
      when Crystal::ClassDef, Crystal::ModuleDef, Crystal::ProcLiteral
        # Another type's instance variables are not this type's.
      end
    end

    # `out << a << b` is `(out << a) << b`: the receiver of the outer call is
    # the inner one, so the chain has to be flattened into `out = out + a + b`
    # rather than nested into an assignment it cannot be applied to.
    private def lower_append(call : Crystal::Call) : Crystal::ASTNode?
      args = [call.args[0]] of Crystal::ASTNode
      base = call.obj
      while (current = base) && current.is_a?(Crystal::Call) &&
            (inner = current.as(Crystal::Call)).name == "<<" && inner.args.size == 1
        args.unshift(inner.args[0])
        base = inner.obj
      end
      return nil unless base

      assignable = assignable_string?(base)
      return nil unless assignable || string_value?(base)

      value = base.transform(self)
      args.each do |argument|
        value = Crystal::Call.new(value, "+", [argument.transform(self).as(Crystal::ASTNode)])
      end
      value.location = call.location

      return value unless assignable

      assignment = Crystal::Assign.new(base.clone, value).at(call.location)
      mark(assignment, call)
      assignment
    end

    private def assignable_string?(node : Crystal::ASTNode) : Bool
      case node
      when Crystal::Var
        @local_strings.includes?(node.name)
      when Crystal::InstanceVar
        @ivar_strings.includes?(node.name)
      else
        false
      end
    end

    # Is this expression a String? Locals and instance variables are answered
    # from what this pass has seen; everything else from the syntax-only type
    # rules in Types.
    private def string_value?(node : Crystal::ASTNode?) : Bool
      return false unless node

      case node
      when Crystal::Var
        @local_strings.includes?(node.as(Crystal::Var).name)
      when Crystal::InstanceVar
        @ivar_strings.includes?(node.as(Crystal::InstanceVar).name)
      when Crystal::Call
        call = node.as(Crystal::Call)
        # `out + x` where `out` is a tracked local is a String even though
        # Types cannot see it.
        if call.name.in?("+", "*", "%") && (obj = call.obj)
          return true if string_value?(obj)
        end
        Types.infer(node) == "String"
      else
        Types.infer(node) == "String"
      end
    end

    private def mark(assignment : Crystal::Assign, call : Crystal::Call) : Nil
      loc = call.location
      note = Notes.record("StringAppend", loc.try(&.filename).try(&.to_s) || "",
        loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
      Notes.tag(assignment, note)
    end
  end
end
