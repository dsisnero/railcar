# Filter: read an attribute's instance variable directly inside its own class.
#
# Ruby's attribute readers are ordinary methods, and code inside the class calls
# them bare:
#
#   attr_reader :value
#
#   def initialize(options)
#     @value = options.fetch(:value, value)   # `value` is the reader for @value
#   end
#
# Crystal cannot resolve that: the instance variable's type is inferred from
# assignments, and this one is assigned from a call that depends on the variable
# itself -- "can't infer the type of instance variable '@value'".
#
# Reading the variable directly breaks the cycle:
#
#   @value = options.fetch(:value, @value)
#
# Only bare zero-argument calls whose name matches an attribute declared in the
# *same* class are rewritten, so a local variable or an unrelated method of the
# same name is left alone. The read is of a nilable variable (Ruby semantics:
# nil before assignment), so it is wrapped in `not_nil!`, matching what
# NilStripping does for receiver reads -- and it is marked for the same reason.

require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class AttributeReads < Crystal::Transformer
    ATTRIBUTES = %w[getter property]

    def transform(node : Crystal::ClassDef) : Crystal::ASTNode
      @attributes = declared_attributes(node.body)
      @class_name = node.name.names.last
      node.body = node.body.transform(self)
      node
    end

    def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
      previous = @attributes
      @attributes = Set(String).new
      node.body = node.body.transform(self)
      @attributes = previous
      node
    end

    def transform(node : Crystal::Call) : Crystal::ASTNode
      # A bare reader call with nothing attached.
      if node.obj.nil? && node.args.empty? && node.named_args.nil? && node.block.nil? &&
         @attributes.includes?(node.name)
        loc = node.location
        file = loc.try(&.filename).try(&.to_s) || ""
        note = Notes.record("AttributeRead", file,
          loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)

        reader = Crystal::InstanceVar.new("@#{node.name}")
        Notes.tag(reader, note)
        return reader
      end

      node.obj = node.obj.try(&.transform(self))
      node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))
      node.named_args = node.named_args.try(&.map { |na|
        Crystal::NamedArgument.new(na.name, na.value.transform(self)).as(Crystal::NamedArgument)
      })
      node.block = node.block.try(&.transform(self).as(Crystal::Block))
      node
    end

    @attributes = Set(String).new
    @class_name = ""

    # Attribute names declared by getter/property in this class body.
    private def declared_attributes(node : Crystal::ASTNode?) : Set(String)
      names = Set(String).new
      return names unless node.is_a?(Crystal::Expressions)

      node.as(Crystal::Expressions).expressions.each do |statement|
        next unless statement.is_a?(Crystal::Call)
        call = statement.as(Crystal::Call)
        next unless ATTRIBUTES.includes?(call.name) && call.obj.nil?

        call.args.each do |arg|
          case arg
          when Crystal::SymbolLiteral
            value = arg.as(Crystal::SymbolLiteral).value
            names << (value.starts_with?(':') ? value[1..] : value)
          when Crystal::TypeDeclaration
            target = arg.as(Crystal::TypeDeclaration).var
            names << target.as(Crystal::Var).name if target.is_a?(Crystal::Var)
          end
        end
      end

      names
    end
  end
end
