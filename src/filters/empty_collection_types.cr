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

module Railcar
  class EmptyCollectionTypes
    # Methods that write into a collection.
    APPENDERS = %w[<< push unshift append]

    record Pending, literal : Crystal::ASTNode, scope : UInt64, name : String

    def self.apply(ast : Crystal::ASTNode) : Crystal::ASTNode
      pass = new
      pass.collect(ast)
      pass.apply_types
      ast
    end

    def initialize
      @pending = [] of Pending
      # {scope, name} => element (or value) type
      @evidence = {} of {UInt64, String} => String
      @scope = 0_u64
    end

    # --- collection ---

    # Single depth-first sweep. Scope is tracked as we descend so that locals
    # resolve per method while instance variables resolve class-wide.
    def collect(node : Crystal::ASTNode?) : Nil
      return unless node

      case node
      when Crystal::Def
        previous = @scope
        @scope = node.object_id
        collect(node.body)
        @scope = previous
      when Crystal::Assign
        record_pending(node.target, node.value)
        collect(node.value)
      when Crystal::OpAssign
        record_append(node.target, node.value)
        collect(node.value)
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
      when Crystal::ClassDef, Crystal::ModuleDef
        collect(node.body)
      when Crystal::If, Crystal::Unless
        collect(node.cond); collect(node.then); collect(node.else)
      when Crystal::While, Crystal::Until
        collect(node.cond); collect(node.body)
      when Crystal::ArrayLiteral
        node.elements.each { |e| collect(e) }
      when Crystal::HashLiteral
        node.entries.each { |e| collect(e.key); collect(e.value) }
      when Crystal::StringInterpolation
        node.expressions.each { |e| collect(e) }
      when Crystal::Return
        collect(node.exp)
      when Crystal::Yield
        node.exps.each { |e| collect(e) }
      end
    end

    private def record_pending(target : Crystal::ASTNode, value : Crystal::ASTNode) : Nil
      return unless empty_collection?(value)
      case target
      when Crystal::Var
        @pending << Pending.new(literal: value, scope: @scope, name: target.name)
      when Crystal::InstanceVar
        @pending << Pending.new(literal: value, scope: 0_u64, name: target.name)
      end
    end

    private def record_call(node : Crystal::Call) : Nil
      return unless APPENDERS.includes?(node.name)
      return unless node.args.size == 1
      obj = node.obj
      return unless obj
      record_append(obj, node.args[0])
    end

    private def record_append(obj : Crystal::ASTNode, value : Crystal::ASTNode) : Nil
      key = case obj
            when Crystal::Var         then {@scope, obj.name}
            when Crystal::InstanceVar then {0_u64, obj.name}
            else
              return
            end

      if type = infer_type(value)
        @evidence[key] ||= type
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
      when Crystal::SymbolLiteral                              then "Symbol"
      when Crystal::BoolLiteral                                then "Bool"
      when Crystal::NumberLiteral                              then number_type(node)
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
      when Crystal::InstanceVar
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
      # Arithmetic on a numeric literal is almost always numeric. A wrong guess
      # fails loudly at compile time rather than silently, because Crystal
      # rejects the literal type at the assignment.
      when "+", "-", "*", "/", "%", "**"
        numeric_type(node)
      when "to_s"        then "String"
      when "to_sym"      then "Symbol"
      when "to_i"        then "Int32"
      when "to_f"        then "Float64"
      when "split"       then "Array(String)"
      when "chars"       then "Array(Char)"
      when "upcase", "downcase", "strip", "capitalize",
           "reverse", "ljust", "rjust", "center", "chomp"
        "String"
      end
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
        type = @evidence[{pending.scope, pending.name}]?
        unless type
          loc = pending.literal.location
          file = loc.try(&.filename).try(&.to_s) || ""
          Notes.record("EmptyCollectionLiteral", file,
            loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
          next
        end

        case literal = pending.literal
        when Crystal::ArrayLiteral
          literal.of = type_node(type)
        when Crystal::HashLiteral
          if type.starts_with?("Hash(") && type.ends_with?(")")
            inner = type.byte_slice(5, type.bytesize - 6)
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
