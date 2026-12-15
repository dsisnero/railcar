# Filter: cast call arguments to the types the callee actually declares.
#
# Ruby resolves argument types at runtime; Crystal does not. The recurring
# failure is a value whose inferred type is a wide union flowing into a
# parameter with a narrower one:
#
#   self.style = options.fetch(:style, {})
#     options is Hash(Symbol, <every value shape in the program>)
#     so fetch returns the whole union, including arrays
#   but style= was observed only ever receiving a Hash
#
# Ruby is fine with this because the array branch is never taken at runtime.
# Crystal rejects it at compile time.
#
# This pass inserts `.as(T)` on arguments whose callee declares a type, which
# is a runtime-checked downcast -- the same thing Ruby does silently, but
# loud when it is wrong. Every inserted cast is marked, because a cast is a
# place where the port stopped proving something.
#
# Conservative by construction:
#   - only methods defined in this program, so stdlib calls are untouched
#   - only when the name maps to a single definition, so overloads are ignored
#   - only positional arguments, and only where a restriction exists

require "compiler/crystal/syntax"
require "./types"
require "../generator/translation_notes"

module Railcar
  class ArgumentCasts < Crystal::Transformer
    @signatures = {} of String => Array(String?)
    @ambiguous = Set(String).new
    # alias name => target method name, from generated forwarding definitions.
    @aliases = {} of String => String
    # Generic type parameters of the enclosing class while gathering; a cast
    # target of T0 at a call site is not a real type and must not be inserted.
    @type_vars = Set(String).new

    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      gather(node)
      # Resolve aliases after the whole tree is scanned, since the target may be
      # defined after the alias. `alias << add_row` must carry add_row's
      # signature, or calls to `<<` look unconstrained and never get a cast.
      @aliases.each do |name, target|
        next unless signature = @signatures[target]?
        next if @signatures[name]? == signature
        @signatures[name] = signature
      end
      node.expressions = node.expressions.map { |e| e.transform(self).as(Crystal::ASTNode) }
      node
    end

    def transform(node : Crystal::Call) : Crystal::ASTNode
      node.obj = node.obj.try(&.transform(self))
      node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))
      node.block = node.block.try(&.transform(self).as(Crystal::Block))

      # `X.new(...)` is `initialize`'s signature; the constructor itself has no
      # parameters of its own to read.
      # `X.new(...)` and `super(...)` both dispatch to an initialize; neither
      # name has a definition of its own to read.
      implicit_initialize = node.name.in?("new", "super")
      if implicit_initialize
        # Constructor calls do not name their class in the signature table;
        # two classes with different initialize signatures make the shared
        # `initialize` entry ambiguous, so no constructor cast is safe.
        return node if @ambiguous.includes?("initialize")
        signature = @signatures["initialize"]?
      else
        signature = @signatures[node.name]?
        return node if @ambiguous.includes?(node.name)
      end
      return node unless signature

      node.args = node.args.map_with_index do |arg, index|
        restriction = signature[index]?
        next arg unless restriction
        # Already annotated and identical? Nothing to do.
        next arg if arg.is_a?(Crystal::Cast) && arg.as(Crystal::Cast).to.to_s == restriction
        # A splat cannot be cast: `(*args).as(T)` is not valid Crystal, and the
        # element type is the compiler's business anyway.
        next arg if arg.is_a?(Crystal::Splat)
        # An argument whose inferred type already fits the restriction needs no
        # runtime check; casting every literal at every inferred signature just
        # adds noise and markers.
        unless arg.is_a?(Crystal::Path)
          if actual = Types.infer(arg)
            next arg if Types.covers?(restriction, actual)
          end
        end

        note = Notes.record("ArgumentCast", "", 0, 0)
        cast = Crystal::Cast.new(arg, Crystal::Parser.parse(restriction).as(Crystal::ASTNode))
        Notes.tag(cast, note)
        cast.as(Crystal::ASTNode)
      end

      node
    end

    # The type Crystal infers for a parameter from its default value.
    private def default_type(node : Crystal::ASTNode?) : String?
      case node
      when Crystal::StringLiteral, Crystal::StringInterpolation then "String"
      when Crystal::SymbolLiteral                               then "Symbol"
      when Crystal::BoolLiteral                                 then "Bool"
      when Crystal::CharLiteral                                 then "Char"
      when Crystal::NumberLiteral
        raw = node.as(Crystal::NumberLiteral).value
        (raw.includes?('.') || raw.includes?('e') || raw.includes?('E')) ? "Float64" : "Int32"
      when Crystal::NilLiteral
        nil
      when Crystal::ArrayLiteral
        elements = node.as(Crystal::ArrayLiteral).elements.compact_map { |e| default_type(e) }.uniq
        elements.size == 1 ? "Array(#{elements.first})" : nil
      end
    end

    # The method a forwarding definition delegates to.
    private def forwarded_target(node : Crystal::ASTNode) : String?
      case node
      when Crystal::Call
        body = node.as(Crystal::Call)
        return body.name if body.obj.nil? && body.args.size == 1 &&
                            body.args[0].is_a?(Crystal::Splat)
      when Crystal::Expressions
        expressions = node.as(Crystal::Expressions).expressions
        return forwarded_target(expressions.last) unless expressions.empty?
      end
      nil
    end

    # name => positional parameter restrictions, from definitions in this program.
    private def gather(node : Crystal::ASTNode?) : Nil
      return unless node

      case node
      when Crystal::Def
        # Forwarding definitions generated from `alias` have a single splat and
        # no real signature; counting them would make the target ambiguous and
        # disable casting for the method that needs it.
        if node.args.size == 1 && node.args[0].name == "args"
          if target = forwarded_target(node.body)
            @aliases[node.name] = target
          end
          gather(node.body)
          return
        end

        # A parameter with no explicit restriction still has a type when it has
        # a default value: Crystal infers it from that literal. Reading only
        # restrictions missed `def initialize(indent = 0)`, so callers passing a
        # union were never narrowed to Int32.
        signature = node.args.map do |arg|
          restriction = arg.restriction.try(&.to_s)
          if restriction
            restriction = nil if @type_vars.includes?(restriction) || restriction == "self"
          end
          restriction || default_type(arg.default_value)
        end
        if @signatures.has_key?(node.name)
          # Two definitions with the same name: overload resolution is the
          # compiler's job, so casts would be a guess. Leave it alone.
          @ambiguous << node.name if @signatures[node.name] != signature
        else
          @signatures[node.name] = signature
        end
        gather(node.body)
      when Crystal::Expressions
        node.expressions.each { |e| gather(e) }
      when Crystal::ClassDef
        outer = @type_vars
        @type_vars = outer + (node.type_vars || [] of String).to_set
        gather(node.body)
        @type_vars = outer
      when Crystal::ModuleDef
        gather(node.body)
      when Crystal::Call
        # A `record(Type(T0, T1), ...)` macro's block declares methods using
        # its generic type parameters; they are type variables, not cast
        # targets, just like ClassDef#type_vars.
        if node.name == "record" && (generic = node.args.first?).is_a?(Crystal::Generic)
          outer = @type_vars
          vars = generic.as(Crystal::Generic).type_vars.map(&.to_s)
          @type_vars = outer + vars.to_set
          gather(node.block.try(&.body))
          @type_vars = outer
        else
          gather(node.block.try(&.body))
        end
      end
    end
  end
end
