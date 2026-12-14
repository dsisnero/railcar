# Filter: annotate method parameters with types observed at runtime.
#
# Nothing in the Ruby source says what `def initialize(options)` receives. With
# observations from tools/observe.rb, this attaches them as Crystal parameter
# restrictions, which is what lets the method type-check:
#
#   def initialize(options)   ->   def initialize(options : Hash(Symbol, String))
#
# A parameter that received several types gets a union, because that is what it
# actually does. A parameter with no usable observation is left alone rather
# than guessed.
#
# Only the container nodes are overridden. Crystal dispatches to the most
# specific Transformer overload, so a generic `transform(node : ASTNode)` here
# would never be reached; letting the base class recurse everything else is
# what makes these three methods run.

require "compiler/crystal/syntax"
require "../generator/observation_types"
require "../generator/prelude"
require "../generator/translation_notes"

module Railcar
  class ApplyObservations < Crystal::Transformer
    def initialize(@observations : ObservationTypes)
      @scope = [] of String
    end

    def transform(node : Crystal::ClassDef) : Crystal::ASTNode
      with_scope(node.name.names.last) do
        node.body = node.body.transform(self)
      end
      node
    end

    def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
      with_scope(node.name.names.last) do
        node.body = node.body.transform(self)
      end
      node
    end

    def transform(node : Crystal::Def) : Crystal::ASTNode
      annotate(node)
      node.body = node.body.transform(self)
      node
    end

    private def with_scope(name : String, &)
      @scope << name
      yield
    ensure
      @scope.pop
    end

    private def annotate(method : Crystal::Def) : Nil
      return if @scope.empty?

      params = @observations[@scope.join("::"), method.name]
      return unless params

      method.args.each do |arg|
        next if arg.name.empty?
        next if arg.restriction # already typed in the source
        type = params[arg.name]?
        next unless type

        # An observed `Railcar::Any` means "we failed to see a type", which is
        # exactly what leaving the parameter unannotated already means -- and
        # unannotated is strictly better, because Crystal can then infer from
        # the method body and its callers instead of being forced into a union
        # that may not contain what actually arrives.
        next if type == Railcar::Prelude::ANY

        # A Ruby parameter defaulting to nil is nilable, and Crystal rejects a
        # default that does not satisfy the restriction.
        if arg.default_value.is_a?(Crystal::NilLiteral) && !type.includes?("Nil")
          type = "#{type} | Nil"
        end

        arg.restriction = type_expression(type)
        annotate_default(arg, type)

        # Keep every erasure countable: a fallback should be the exception, and
        # a rising count is the signal that inference is not carrying its weight.
        if type.includes?(Railcar::Prelude::ANY)
          loc = method.location
          file = loc.try(&.filename).try(&.to_s) || ""
          note = Notes.record("TypeFallback", file,
            loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
          Notes.tag(arg, note)
        end
      end
    end

    # `def f(array : Array(String) = [])` still fails: a restriction types the
    # parameter, not the literal. Empty defaults need annotating in place.
    private def annotate_default(arg : Crystal::Arg, type : String) : Nil
      default = arg.default_value
      return unless default

      base = type.ends_with?(" | Nil") ? type.byte_slice(0, type.bytesize - 6) : type

      case default
      when Crystal::ArrayLiteral
        return unless default.elements.empty?
        return unless member = first_container(base, "Array")
        inner = member.byte_slice(6, member.bytesize - 7)
        default.of = type_expression(inner)
      when Crystal::HashLiteral
        return unless default.entries.empty?
        return unless member = first_container(base, "Hash")
        inner = member.byte_slice(5, member.bytesize - 6)
        key, _sep, value = inner.partition(", ")
        default.of = Crystal::HashLiteral::Entry.new(type_expression(key), type_expression(value))
      end
    end

    # The first `Name(...)` member of a type expression. A union restriction
    # still needs one concrete type for the default literal, and any member
    # satisfies the union. Parenthesis matching, because unions nest inside
    # generic arguments.
    private def first_container(type : String, name : String) : String?
      index = type.index("#{name}(")
      return nil unless index

      depth = 0
      position = index + name.size
      while position < type.bytesize
        case type.byte_at(position).unsafe_chr
        when '(' then depth += 1
        when ')' then depth -= 1
        end
        return type.byte_slice(index, position - index + 1).to_s if depth == 0
        position += 1
      end
      nil
    end

    private def type_expression(type : String) : Crystal::ASTNode
      Crystal::Parser.parse(type).as(Crystal::ASTNode)
    rescue
      Crystal::Path.new("String")
    end
  end
end
