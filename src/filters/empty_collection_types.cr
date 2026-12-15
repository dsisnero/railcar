# Filter: give empty collection literals an element type.
#
# Ruby's collections are untyped, so `results = []` is legal and complete.
# Crystal fixes an array's element type at the literal, so a bare `[]` is a
# compile error: it needs `[] of String`.
#
# This pass reconstructs the type from *usage*. It looks for writes into the
# collection and infers the element type from the first value whose type is
# decidable from syntax alone:
#
#   rows = []            # needs a type
#   rows << "name"       # => [] of String
#   rows.push(42)        # => [] of Int32
#
# Locals are keyed by their enclosing method, so the same name in two methods
# never merges. Instance variables are keyed globally, which is what makes the
# common shape work: `@rows = []` in #initialize, `@rows << x` elsewhere.
#
# It is deliberately conservative. When there is no evidence, or the evidence
# is itself undecidable, the literal is left bare and a T000 marker records it.
# Guessing would be worse than a compile error, because Crystal would then
# happily coerce whatever flows in.

require "compiler/crystal/syntax"
require "../generator/translation_notes"
require "../generator/prelude"

module Railcar
  class EmptyCollectionTypes
    # Methods that write into a collection.
    APPENDERS = %w[<< push unshift append]

    record Pending, literal : Crystal::ASTNode, scope : UInt64, name : String

    def self.apply(ast : Crystal::ASTNode, returns : Hash(String, String) = {} of String => String) : Crystal::ASTNode
      pass = new(returns)
      pass.collect(ast)
      pass.apply_types
      # Anything still bare has no assignment context at all (a call argument,
      # a return value). Give it the placeholder so the program compiles; the
      # semantic pass is what turns these into real types.
      pass.fill_remaining(ast)
      ast
    end

    # Last-resort sweep: every empty literal still without a type becomes Any.
    def fill_remaining(node : Crystal::ASTNode?) : Nil
      return unless node

      case node
      when Crystal::ArrayLiteral
        if node.elements.empty? && node.of.nil?
          node.of = Crystal::Parser.parse(Railcar::Prelude::ANY).as(Crystal::ASTNode)
          note_fallback(node)
        end
        node.elements.each { |e| fill_remaining(e) }
      when Crystal::HashLiteral
        if node.entries.empty? && node.of.nil?
          any = Railcar::Prelude::ANY
          node.of = Crystal::HashLiteral::Entry.new(
            Crystal::Path.new("Symbol"), Crystal::Parser.parse(any).as(Crystal::ASTNode))
          note_fallback(node)
        end
        node.entries.each { |e| fill_remaining(e.key); fill_remaining(e.value) }
      when Crystal::Expressions        then node.expressions.each { |e| fill_remaining(e) }
      when Crystal::VisibilityModifier then fill_remaining(node.exp)
      when Crystal::Cast, Crystal::NilableCast
        fill_remaining(node.obj)
      when Crystal::Def
        node.args.each { |arg| fill_remaining(arg.default_value) }
        fill_remaining(node.body)
      when Crystal::ClassDef, Crystal::ModuleDef then fill_remaining(node.body)
      when Crystal::Assign                       then fill_remaining(node.value)
      when Crystal::OpAssign                     then fill_remaining(node.value)
      when Crystal::MultiAssign                  then node.values.each { |v| fill_remaining(v) }
      when Crystal::If, Crystal::Unless
        fill_remaining(node.cond)
        fill_remaining(node.then)
        fill_remaining(node.else)
      when Crystal::While, Crystal::Until
        fill_remaining(node.cond)
        fill_remaining(node.body)
      when Crystal::Case
        fill_remaining(node.cond)
        node.whens.each { |w| fill_remaining(w.body) }
        fill_remaining(node.else)
      when Crystal::ExceptionHandler
        fill_remaining(node.body)
        node.rescues.try &.each { |r| fill_remaining(r.body) }
        fill_remaining(node.else)
        fill_remaining(node.ensure)
      when Crystal::Block               then fill_remaining(node.body)
      when Crystal::ProcLiteral         then fill_remaining(node.def.body)
      when Crystal::StringInterpolation then node.expressions.each { |e| fill_remaining(e) }
      when Crystal::Or, Crystal::And
        fill_remaining(node.left)
        fill_remaining(node.right)
      when Crystal::Return then fill_remaining(node.exp)
      when Crystal::Yield  then node.exps.each { |e| fill_remaining(e) }
      when Crystal::Call
        fill_remaining(node.obj)
        node.args.each { |a| fill_remaining(a) }
        node.named_args.try &.each { |na| fill_remaining(na.value) }
        fill_remaining(node.block.try &.body)
      end
    end

    private def note_fallback(node : Crystal::ASTNode) : Nil
      loc = node.location
      file = loc.try(&.filename).try(&.to_s) || ""
      Notes.record("EmptyCollectionLiteral", file,
        loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
    end

    def initialize(@returns : Hash(String, String) = {} of String => String)
      @pending = [] of Pending
      # {scope, name} => element (or value) type
      @evidence = {} of {UInt64, String} => String
      # Keys that received an append (`<<`, `+=`, index write), as opposed to
      # a parameter/ivar type seed. Only these can widen a non-empty literal.
      @append_keys = Set({UInt64, String}).new
      @append_evidence = {} of {UInt64, String} => String
      # Writes through an index (`h[:k] = v` / `h[:k] ||= v`) record their key
      # and value types separately so an empty Hash literal can become
      # Hash(K, V) instead of falling back to Symbol => Any.
      @hash_keys = {} of {UInt64, String} => String
      @hash_values = {} of {UInt64, String} => String
      @scope = 0_u64
    end

    # --- collection ---

    # Single depth-first sweep. Scope is tracked as we descend so that locals
    # resolve per method while instance variables resolve class-wide.
    def collect(node : Crystal::ASTNode?) : Nil
      return unless node

      case node
      when Crystal::Cast, Crystal::NilableCast
        collect(node.obj)
      when Crystal::Def
        previous = @scope
        @scope = node.object_id
        node.args.each { |arg| collect(arg.default_value) }
        seed_parameters(node)
        collect(node.body)
        @scope = previous
      when Crystal::MultiAssign
        # `@value, options = options, {}` -- correlate targets with values so an
        # empty literal still gets an assignment context.
        node.targets.each_with_index do |target, index|
          value = node.values[index]?
          record_pending(target, value) if value
        end
        node.values.each { |v| collect(v) }
      when Crystal::Assign
        record_pending(node.target, node.value)
        # Walk the value before inferring it: `@xs = items.map { |i| row = f(i);
        # row }` only has a type once `row` has been collected.
        collect(node.value)
        note_local_type(node.target, node.value)
      when Crystal::OpAssign
        # `attrs ||= {}` both writes an empty literal and provides evidence.
        record_pending(node.target, node.value)
        collect(node.value)
        target = node.target
        if (call = target.as?(Crystal::Call)) && call.name == "[]" &&
           (obj = call.obj) && !call.args.empty?
          record_index_write(obj, call.args[0], node.value)
        else
          record_append(target, node.value)
        end
      when Crystal::Call
        record_call(node)
        collect(node.obj)
        node.args.each { |a| collect(a) }
        node.named_args.try &.each { |na| collect(na.value) }
        collect(node.block.try &.body)
      when Crystal::Expressions
        node.expressions.each { |e| collect(e) }
      when Crystal::Block
        collect(node.body)
      when Crystal::ProcLiteral
        collect(node.def.body)
      when Crystal::VisibilityModifier
        collect(node.exp)
      when Crystal::ClassDef, Crystal::ModuleDef
        collect(node.body)
      when Crystal::TypeDeclaration
        declaration = node.as(Crystal::TypeDeclaration)
        name = case target = declaration.var
               when Crystal::InstanceVar, Crystal::ClassVar then target.name
               end
        if name
          type = declaration.declared_type.to_s
          unless type == Railcar::Prelude::ANY
            @evidence[{0_u64, name}] ||= type
          end
        end
        collect(declaration.value) if declaration.value
      when Crystal::If, Crystal::Unless
        balance_branches(node.then, node.else)
        collect(node.cond); collect(node.then); collect(node.else)
      when Crystal::While, Crystal::Until
        collect(node.cond); collect(node.body)
      when Crystal::Case
        collect(node.cond)
        node.whens.each { |w| collect(w.body) }
        collect(node.else)
      when Crystal::ExceptionHandler
        collect(node.body)
        node.rescues.try &.each { |r| collect(r.body) }
        collect(node.else)
        collect(node.ensure)
      when Crystal::ArrayLiteral
        node.elements.each { |e| collect(e) }
      when Crystal::HashLiteral
        node.entries.each { |e| collect(e.key); collect(e.value) }
      when Crystal::StringInterpolation
        node.expressions.each { |e| collect(e) }
      when Crystal::Or, Crystal::And
        collect(node.left)
        collect(node.right)
      when Crystal::Return
        collect(node.exp)
      when Crystal::Yield
        node.exps.each { |e| collect(e) }
      end
    end

    # Follow local type propagation: `cell = Cell.new(...)` means a later
    # `@cells << cell` has a known element type.
    private def note_local_type(target : Crystal::ASTNode, value : Crystal::ASTNode) : Nil
      return if empty_collection?(value)

      key = case target
            when Crystal::Var
              {@scope, target.name}
            when Crystal::InstanceVar, Crystal::ClassVar
              {0_u64, target.name}
            else
              return
            end

      if type = infer_type(value)
        @evidence[key] ||= type
      end
    end

    # A parameter annotated from runtime observations is excellent evidence for
    # the collections it is later assigned to.
    private def seed_parameters(node : Crystal::Def) : Nil
      node.args.each do |arg|
        next if arg.name.empty?
        restriction = arg.restriction
        next unless restriction
        @evidence[{@scope, arg.name}] = restriction.to_s
      end
    end

    private def record_pending(target : Crystal::ASTNode, value : Crystal::ASTNode) : Nil
      # `buffer = cond ? [Separator.new] : []` has the literals in the branches,
      # but they are still elements of the same variable.
      case value
      when Crystal::If
        branch = value.as(Crystal::If)
        record_pending(target, branch.then) if branch.then
        record_pending(target, branch.else) if branch.else
        return
      when Crystal::Unless
        branch = value.as(Crystal::Unless)
        record_pending(target, branch.then) if branch.then
        record_pending(target, branch.else) if branch.else
        return
      end
      # Empty literals always need annotation (or the Any fallback). A non-empty
      # Array literal assigned to a variable that later receives a broader
      # element type (e.g. `buffer = [Separator.new(...)]` followed by
      # `buffer << row`) also needs its element type widened, or Crystal fixes
      # the array at Separator and rejects the Row append.
      return unless empty_collection?(value) || value.is_a?(Crystal::ArrayLiteral)
      case target
      when Crystal::Var
        @pending << Pending.new(literal: value, scope: @scope, name: target.name)
      when Crystal::InstanceVar, Crystal::ClassVar
        @pending << Pending.new(literal: value, scope: 0_u64, name: target.name)
      end
    end

    private def record_call(node : Crystal::Call) : Nil
      obj = node.obj
      return unless obj

      if APPENDERS.includes?(node.name) && node.args.size == 1
        record_append(obj, node.args[0])
      elsif node.name == "[]=" && node.args.size == 2
        # `xs[i] = value` is a hash or array write; the value gives the type.
        record_index_write(obj, node.args[0], node.args[1])
      end
    end

    private def record_index_write(obj : Crystal::ASTNode, key_node : Crystal::ASTNode,
                                   value : Crystal::ASTNode) : Nil
      key = case obj
            when Crystal::Var                            then {@scope, obj.name}
            when Crystal::InstanceVar, Crystal::ClassVar then {0_u64, obj.name}
            else
              return
            end
      if value_type = infer_type(value)
        @hash_values[key] ||= value_type
        @evidence[key] ||= value_type
        @append_evidence[key] ||= value_type
        @append_keys << key
      end
      if key_type = infer_type(key_node)
        @hash_keys[key] ||= key_type
      end
    end

    private def record_append(obj : Crystal::ASTNode, value : Crystal::ASTNode) : Nil
      key = case obj
            when Crystal::Var                            then {@scope, obj.name}
            when Crystal::InstanceVar, Crystal::ClassVar then {0_u64, obj.name}
            else
              return
            end

      if type = infer_type(value)
        @evidence[key] ||= type
        @append_evidence[key] ||= type
        @append_keys << key
      end
    end

    # `if cond then call else [] end` -- the empty branch is whatever the other
    # branch is. Without this, an empty literal with no assignment target has no
    # context at all, and Crystal refuses it.
    private def balance_branches(a : Crystal::ASTNode, b : Crystal::ASTNode) : Nil
      if empty_collection?(a) && (type = infer_type(b))
        annotate(a, type)
      elsif empty_collection?(b) && (type = infer_type(a))
        annotate(b, type)
      end
    end

    private def annotate(literal : Crystal::ASTNode, type : String) : Nil
      base = type.ends_with?(" | Nil") ? type.byte_slice(0, type.bytesize - 6) : type
      case literal
      when Crystal::ArrayLiteral
        element = base.starts_with?("Array(") && base.ends_with?(")") ? base.byte_slice(6, base.bytesize - 7) : base
        literal.of = type_node(element)
      when Crystal::HashLiteral
        if base.starts_with?("Hash(") && base.ends_with?(")")
          inner = base.byte_slice(5, base.bytesize - 6)
          key, _sep, value = inner.partition(", ")
          literal.of = Crystal::HashLiteral::Entry.new(type_node(key), type_node(value))
        end
      end
    end

    private def empty_collection?(node : Crystal::ASTNode) : Bool
      case node
      when Crystal::ArrayLiteral then node.elements.empty?
      when Crystal::HashLiteral  then node.entries.empty?
      else
        false
      end
    end

    # --- inference ---

    # Shallow by design: only expressions whose Crystal type follows from the
    # syntax. Anything else is nil, which surfaces as a marker rather than a
    # wrong annotation.
    private def infer_type(node : Crystal::ASTNode) : String?
      case node
      when Crystal::StringLiteral, Crystal::StringInterpolation then "String"
      when Crystal::SymbolLiteral                               then "Symbol"
      when Crystal::BoolLiteral                                 then "Bool"
      when Crystal::NumberLiteral                               then number_type(node)
      when Crystal::ArrayLiteral
        element = common_type(node.elements)
        element ? "Array(#{element})" : nil
      when Crystal::HashLiteral
        keys = common_type(node.entries.map(&.key))
        values = common_type(node.entries.map(&.value))
        keys && values ? "Hash(#{keys}, #{values})" : nil
      when Crystal::Path
        node.names.last
      when Crystal::Var
        @evidence[{@scope, node.name}]?
      when Crystal::InstanceVar, Crystal::ClassVar
        @evidence[{0_u64, node.name}]?
      when Crystal::Call
        infer_call(node)
      end
    end

    private def infer_call(node : Crystal::Call) : String?
      # Foo.new => Foo
      if node.name == "new" && (obj = node.obj).is_a?(Crystal::Path)
        return obj.as(Crystal::Path).names.last
      end

      case node.name
      # map/collect return an Array of whatever the block returns.
      when "map", "collect", "flat_map"
        if block = node.block
          if inner = infer_type(tail(block.body))
            return "Array(#{inner})"
          end
        end
        return nil
        # Arithmetic on a numeric literal is almost always numeric. A wrong guess
        # fails loudly at compile time rather than silently, because Crystal
        # rejects the literal type at the assignment.
      when "+", "-", "*", "/", "%", "**"
        numeric_type(node)
      when "to_s"   then "String"
      when "to_sym" then "Symbol"
      when "to_i"   then "Int32"
      when "to_f"   then "Float64"
      when "split"  then "Array(String)"
      when "chars"  then "Array(Char)"
      when "upcase", "downcase", "strip", "capitalize",
           "reverse", "ljust", "rjust", "center", "chomp"
        "String"
      else
        # Last resort: what this method was observed to return.
        @returns[node.name]?
      end
    end

    # The value of a block or method body is its last expression, so `map` over
    # a multi-statement block infers from the final one.
    private def tail(node : Crystal::ASTNode) : Crystal::ASTNode
      current = node
      while current.is_a?(Crystal::Expressions)
        expressions = current.as(Crystal::Expressions).expressions
        break if expressions.empty?
        current = expressions.last
      end
      current
    end

    private def numeric_type(node : Crystal::Call) : String?
      operands = [] of Crystal::ASTNode
      operands << node.obj.not_nil! if node.obj
      operands.concat(node.args)

      literals = operands.select(Crystal::NumberLiteral)
      return nil if literals.empty?
      if literals.any? { |n| number_type(n) == "Float64" }
        "Float64"
      else
        "Int32"
      end
    end

    private def number_type(node : Crystal::NumberLiteral) : String
      raw = node.value
      if raw.includes?('.') || raw.includes?('e') || raw.includes?('E')
        "Float64"
      else
        "Int32"
      end
    end

    private def common_type(nodes : Array(Crystal::ASTNode)) : String?
      types = nodes.compact_map { |n| infer_type(n) }.uniq
      types.size == 1 ? types.first : nil
    end

    # --- application ---

    def apply_types : Nil
      @pending.each do |pending|
        key = {pending.scope, pending.name}
        type = @evidence[key]?

        if pending.literal.is_a?(Crystal::HashLiteral)
          if value_type = @hash_values[key]?
            key_type = @hash_keys[key]? || "Symbol"
            type = "Hash(#{key_type}, #{value_type})"
          end
        end

        # No evidence anywhere. Emit the Any placeholder rather than a bare
        # literal, so the program still compiles and Crystal's semantic phase
        # can be run over it to read the real type back (see --infer). Non-empty
        # literals already have a type from their elements, so leave those alone.
        unless type
          if !empty_collection?(pending.literal)
            next
          end
          loc = pending.literal.location
          file = loc.try(&.filename).try(&.to_s) || ""
          Notes.record("EmptyCollectionLiteral", file,
            loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
          type = pending.literal.is_a?(Crystal::HashLiteral) ? "Hash(Symbol, #{Railcar::Prelude::ANY})" : "Array(#{Railcar::Prelude::ANY})"
        end

        # Evidence inherited from a parameter annotation is a whole container
        # type, possibly nilable. The literal itself is never nil, so drop Nil
        # before deciding how to annotate it.
        base = type.ends_with?(" | Nil") ? type.byte_slice(0, type.bytesize - 6) : type

        case literal = pending.literal
        when Crystal::ArrayLiteral
          element = base.starts_with?("Array(") && base.ends_with?(")") ? base.byte_slice(6, base.bytesize - 7) : base
          if !literal.elements.empty?
            # Only widen a non-empty literal when this variable is appended to
            # and the literal's own element type differs from the append type.
            next unless @append_keys.includes?(key)
            appended = @append_evidence[key]?
            if appended
              element = appended.starts_with?("Array(") && appended.ends_with?(")") ? appended.byte_slice(6, appended.bytesize - 7) : appended
            end
            if own = common_type(literal.elements)
              element = "#{element} | #{own}" unless element == own || element.split(" | ").includes?(own)
            end
          end
          literal.of = type_node(element)
        when Crystal::HashLiteral
          if base.starts_with?("Hash(") && base.ends_with?(")")
            inner = base.byte_slice(5, base.bytesize - 6)
            key, _sep, value = inner.partition(", ")
            literal.of = Crystal::HashLiteral::Entry.new(type_node(key), type_node(value))
          end
        end
      end
    end

    # A type annotation is an AST fragment, so parse the string form back.
    private def type_node(type : String) : Crystal::ASTNode
      Crystal::Parser.parse(type).as(Crystal::ASTNode)
    rescue
      Crystal::Path.new("String")
    end
  end
end
