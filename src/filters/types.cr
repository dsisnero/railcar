# Syntax-only type inference shared by lowering passes.
#
# Deliberately shallow: only expressions whose Crystal type follows from the
# shape of the code. The lower-level API reports an explicit Outcome:
#   - Known(type): proven from syntax, a variable environment, or a harvested
#     method return
#   - Unknown: no evidence; callers must not emit a restriction from it
#   - Bottom: the expression does not return normally (raise/return/break/next),
#     so it contributes nothing to a union
# `infer` remains the convenient `String?` view for callers that only need a
# known type. `Railcar::Any` is never manufactured here; that placeholder is
# reserved for the marked observation/collection fallback.
#
# Used by the recursive-lambda lowering and the signature fixpoint pass, which
# Ruby leaves untyped and Crystal rejects.

require "compiler/crystal/syntax"

module Railcar
  module Types
    enum OutcomeKind
      Known
      Unknown
      Bottom
    end

    record Outcome, kind : OutcomeKind, type : String? do
      def self.known(type : String) : Outcome
        new(OutcomeKind::Known, type)
      end

      def self.unknown : Outcome
        new(OutcomeKind::Unknown, nil)
      end

      def self.bottom : Outcome
        new(OutcomeKind::Bottom, nil)
      end

      def known? : Bool
        @kind.known? && !@type.nil?
      end

      def bottom? : Bool
        @kind.bottom?
      end

      def unknown? : Bool
        @kind.unknown?
      end
    end

    # Parse a type expression (`Hash(Symbol | Nil, String | Nil) | Nil`).
    # Plain Crystal::Parser.parse treats a top-level `| Nil` as a method call
    # on `Hash(...)`, so parse it in type-declaration position and extract the
    # declared type AST.
    def self.parse_type(type : String) : Crystal::ASTNode?
      parsed = Crystal::Parser.parse("x : #{type}")
      return nil unless parsed.is_a?(Crystal::TypeDeclaration)
      parsed.as(Crystal::TypeDeclaration).declared_type
    rescue
      nil
    end

    MAX_DEPTH =  16
    MAX_NODES = 512

    # Combine alternatives (if/case branches, return paths). Bottom paths
    # vanish; any Unknown alternative makes the result Unknown so callers never
    # turn missing evidence into a narrow type.
    def self.combine(outcomes : Array(Outcome)) : Outcome
      return Outcome.unknown if outcomes.any?(&.unknown?)
      known = outcomes.select(&.known?).compact_map(&.type)
      return Outcome.bottom if known.empty? && outcomes.any?(&.bottom?)
      return Outcome.unknown if known.empty?
      type = union(known)
      type ? Outcome.known(type) : Outcome.unknown
    end

    # Join type expressions, flattening top-level unions while preserving
    # unions nested inside generic arguments: Hash(Symbol, Int32 | String) is
    # one alternative.
    def self.union(types : Enumerable(String)) : String?
      parts = [] of String
      types.each do |type|
        split_top_level(type).each do |part|
          parts << part unless parts.includes?(part)
        end
      end
      return nil if parts.empty?
      parts.join(" | ")
    end

    private def self.split_top_level(type : String) : Array(String)
      parts = [] of String
      depth = 0
      start = 0
      i = 0
      while i < type.size
        char = type[i]
        case char
        when '(' then depth += 1
        when ')' then depth -= 1 if depth > 0
        when ' '
          if depth == 0 && type[i, 3]? == " | "
            parts << type[start...i].strip
            i += 3
            start = i
            next
          end
        end
        i += 1
      end
      parts << type[start..].strip
      parts.reject(&.empty?)
    end

    # True when every top-level alternative of `actual` is already in
    # `declared` (for example Int32 is covered by Int32 | Nil). Used to avoid
    # inserting redundant casts at call sites whose inferred type already fits.
    def self.covers?(declared : String, actual : String) : Bool
      declared_parts = split_top_level(declared)
      actual_parts = split_top_level(actual)
      actual_parts.all? { |part| declared_parts.includes?(part) }
    end

    # Types carried across inference rounds are bounded so a recursive method
    # cannot grow a type forever. Over the bound is Unknown (no annotation),
    # not a guess.
    def self.bounded(type : String) : String?
      depth = 0
      max_depth = 0
      type.each_char do |char|
        if char == '('
          depth += 1
          max_depth = depth if depth > max_depth
        elsif char == ')' && depth > 0
          depth -= 1
        end
      end
      nodes = type.scan(/[A-Za-z_][A-Za-z0-9_:?]*/).size
      max_depth <= MAX_DEPTH && nodes <= MAX_NODES ? type : nil
    end

    ARITHMETIC = %w[+ - * / % **]
    COMPARISON = %w[< <= > >= == != ===]
    STRINGY    = %w[upcase downcase strip lstrip rstrip capitalize reverse
      chomp sub gsub split chars include? start_with? end_with? b]

    # Methods that answer with a String when handed one. `sub`/`gsub`/`tr` are
    # absent on purpose: they can return non-Strings when the replacement is one
    # (Ruby's `sub` on a String always answers String, but keeping the list to
    # argument-free forms means no argument has to be inspected).
    STRING_PRESERVING = %w[upcase downcase capitalize reverse strip lstrip rstrip
      chomp chop squeeze titleize lchop rchop delete_prefix delete_suffix succ
      dup clone freeze inspect scrub]

    def self.number_type(node : Crystal::NumberLiteral) : String
      raw = node.value
      (raw.includes?('.') || raw.includes?('e') || raw.includes?('E')) ? "Float64" : "Int32"
    end

    # Outcome of an expression. Control-flow shapes that contribute unknown
    # paths or Bottom are handled here; leaf shapes reuse the shallow syntax
    # inference below.
    def self.analyze(node : Crystal::ASTNode?) : Outcome
      return Outcome.unknown unless node

      case node
      when Crystal::Return, Crystal::Break, Crystal::Next
        Outcome.bottom
      when Crystal::Expressions
        return Outcome.unknown if node.expressions.empty?
        analyze(node.expressions.last)
      when Crystal::Assign
        analyze(node.value)
      when Crystal::If, Crystal::Unless
        yes = analyze(node.then)
        else_node = node.else
        no = else_node.is_a?(Crystal::Nop) || else_node.nil? ? Outcome.known("Nil") : analyze(else_node)
        combine([yes, no])
      when Crystal::Case
        branches = node.whens.map { |w| analyze(w.body) }
        else_node = node.else
        branches << (else_node.nil? ? Outcome.known("Nil") : analyze(else_node))
        combine(branches)
      when Crystal::ExceptionHandler
        branches = [] of Outcome
        branches << analyze(node.body)
        node.rescues.try &.each { |r| branches << analyze(r.body) }
        branches << analyze(node.else) if node.else
        combine(branches)
      when Crystal::Call
        if node.name.in?("raise", "fail") &&
           (node.obj.nil? || (node.obj.is_a?(Crystal::Var) && node.obj.as(Crystal::Var).name == "self"))
          Outcome.bottom
        else
          known_or_unknown(infer(node))
        end
      else
        known_or_unknown(infer(node))
      end
    end

    private def self.known_or_unknown(type : String?) : Outcome
      type ? Outcome.known(type) : Outcome.unknown
    end

    # Best-effort type of an expression, or nil. `returns` optionally maps a
    # method name to the type its definition returns, so a call whose receiver
    # has no static type can still contribute its result type.
    def self.infer(node : Crystal::ASTNode?, returns : Hash(String, String)? = nil) : String?
      return nil unless node

      case node
      when Crystal::StringLiteral, Crystal::StringInterpolation then "String"
      when Crystal::SymbolLiteral                               then "Symbol"
      when Crystal::BoolLiteral                                 then "Bool"
      when Crystal::NilLiteral                                  then "Nil"
      when Crystal::NumberLiteral                               then number_type(node)
      when Crystal::Path                                        then node.names.last
      when Crystal::ArrayLiteral
        elements = node.elements.compact_map { |e| infer(e, returns) }.uniq
        if elements.size == 1
          "Array(#{elements.first})"
        elsif !elements.empty?
          "Array(#{elements.join(" | ")})"
        end
      when Crystal::Expressions
        node.expressions.reverse_each do |expr|
          next if expr.is_a?(Crystal::Nop)
          return infer(expr, returns)
        end
        nil
      when Crystal::If, Crystal::Unless
        then_type = infer(node.then, returns).as(String?)
        else_type = infer(node.else, returns).as(String?)
        if then_type && else_type
          union([then_type, else_type] of String)
        end
      when Crystal::ExceptionHandler
        infer(node.body, returns) ||
          node.rescues.try(&.first?.try(&.body)).try { |body| infer(body, returns) }
      when Crystal::Not
        "Bool"
      when Crystal::TypeDeclaration
        infer(node.value, returns) || node.declared_type.to_s
      when Crystal::Cast
        node.to.to_s
      when Crystal::Call
        infer_call(node, returns)
      end
    end

    private def self.infer_call(node : Crystal::Call,
                                returns : Hash(String, String)? = nil) : String?
      # Foo.new => Foo
      if node.name == "new" && (obj = node.obj).is_a?(Crystal::Path)
        return obj.as(Crystal::Path).names.last
      end

      if returns && (known = returns[node.name]?)
        return known
      end

      case node.name
      when "to_s"                             then "String"
      when "to_i"                             then "Int32"
      when "to_f"                             then "Float64"
      when "to_sym"                           then "Symbol"
      when "abs"                              then infer(node.obj, returns)
      when "round", "ceil", "floor"           then infer(node.obj, returns)
      when "freeze", "dup", "clone", "itself" then infer(node.obj, returns)
      when "==", "!=", "<", "<=", ">", ">=", "===", "!", "nil?", "empty?",
           "is_a?", "responds_to?", "include?", "includes?", "start_with?",
           "end_with?", "matches?", "has_key?", "key?", "respond_to?"
        "Bool"
      when "<=>"
        "Int32"
      when "size", "length"
        "Int32"
      when "+", "*", "%"
        operands = [] of Crystal::ASTNode
        operands << node.obj.not_nil! if node.obj
        operands.concat(node.args)
        # A String operand makes the result a String for these three, and Ruby
        # builds strings with them constantly (`" " * indent`, `"%d" % n`).
        return "String" if operands.any? { |o| infer(o, returns) == "String" }
        if node.name == "+"
          types = operands.compact_map { |o| infer(o, returns) }
          if types.size == operands.size && types.all? { |t| t.starts_with?("Array(") } &&
             types.uniq.size == 1
            return types.first
          end
        end
        numeric_type(operands)
      when "-", "/", "**"
        operands = [] of Crystal::ASTNode
        operands << node.obj.not_nil! if node.obj
        operands.concat(node.args)
        numeric_type(operands)
      else
        # Methods that answer with a String whenever they are given one.
        if STRING_PRESERVING.includes?(node.name) && (obj = node.obj) &&
           infer(obj, returns) == "String"
          return "String"
        end
        nil
      end
    end

    # Result type of a purely numeric operator, or nil when the operands do not
    # say.
    private def self.numeric_type(operands : Array(Crystal::ASTNode)) : String?
      literals = operands.select(Crystal::NumberLiteral)
      if literals.any? { |l| number_type(l) == "Float64" }
        "Float64"
      elsif !literals.empty?
        "Int32"
      end
    end

    # Hints gathered from how a value is used, for when no call site says.
    # Returns a type only when every hint agrees, so it never contradicts.
    def self.hints_for(name : String, body : Crystal::ASTNode?) : String?
      hints = [] of String
      scan_hints(body, name, hints)
      unique = hints.uniq
      unique.size == 1 ? unique.first : nil
    end

    private def self.scan_hints(node : Crystal::ASTNode?, name : String, hints : Array(String)) : Nil
      return unless node

      case node
      when Crystal::StringInterpolation
        # Anything interpolated is stringified, so it is weak evidence; only
        # recorded when nothing stronger appears.
        node.expressions.each do |e|
          hints << "String" if e.is_a?(Crystal::Var) && e.as(Crystal::Var).name == name
          scan_hints(e, name, hints)
        end
      when Crystal::Call
        call = node
        arithmetic = ARITHMETIC.includes?(call.name) || COMPARISON.includes?(call.name)
        if call.obj.is_a?(Crystal::Var) && call.obj.as(Crystal::Var).name == name
          if arithmetic
            argument = Types.infer(call.args.first?)
            hints << (argument || "Int32")
          elsif STRINGY.includes?(call.name)
            hints << "String"
          end
        end
        # The parameter can also be an operand on the right: `a + b` says b is
        # numeric too, from the other side's type when it is known.
        if arithmetic
          call.args.each do |arg|
            next unless arg.is_a?(Crystal::Var) && arg.as(Crystal::Var).name == name
            others = [] of Crystal::ASTNode
            others << call.obj.not_nil! if call.obj
            others.concat(call.args)
            other = others.find { |o| !(o.is_a?(Crystal::Var) && o.as(Crystal::Var).name == name) }
            hints << (Types.infer(other) || "Int32")
          end
        end
        # A parameter used as an index is an integer.
        if call.name == "[]" && call.args.any? { |a| a.is_a?(Crystal::Var) && a.as(Crystal::Var).name == name }
          hints << "Int32"
        end
        scan_hints(call.obj, name, hints)
        call.args.each { |a| scan_hints(a, name, hints) }
        scan_hints(call.block.try(&.body), name, hints)
      when Crystal::Expressions
        node.expressions.each { |e| scan_hints(e, name, hints) }
      when Crystal::Assign
        scan_hints(node.value, name, hints)
      when Crystal::If, Crystal::Unless
        scan_hints(node.cond, name, hints)
        scan_hints(node.then, name, hints)
        scan_hints(node.else, name, hints)
      when Crystal::ExceptionHandler
        scan_hints(node.body, name, hints)
        node.rescues.try(&.each { |rescue_node| scan_hints(rescue_node.body, name, hints) })
        scan_hints(node.else, name, hints)
        scan_hints(node.ensure, name, hints)
      when Crystal::ArrayLiteral
        node.elements.each { |e| scan_hints(e, name, hints) }
      when Crystal::HashLiteral
        node.entries.each { |e| scan_hints(e.key, name, hints); scan_hints(e.value, name, hints) }
      when Crystal::Block
        scan_hints(node.body, name, hints)
      end
    end
  end
end
