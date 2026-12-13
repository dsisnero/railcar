# Filter: give Crystal's property/getter/setter macros an explicit type.
#
# Ruby's attribute macros declare an instance variable with no type at all:
#
#   attr_accessor :border
#
# Crystal's equivalents declare the variable too, but Crystal has to *infer*
# its type from an assignment somewhere. A class that only ever assigns through
# the setter leaves it unprovable -- "can't infer the type of instance variable
# '@border'" -- which is legal Ruby and not legal Crystal.
#
# The type is discoverable: the writer is an ordinary method, so the runtime
# observation pass already recorded what it receives (`Style#border=(val)`).
# This reads that back and emits a typed property, which is both correct and the
# idiomatic Crystal spelling:
#
#   property border : Terminal::Table::Border?
#
# The type is made nilable because that is what Ruby means: an instance variable
# is nil until something assigns it. NilStripping then knows to insert
# `not_nil!` at reads, since it treats these declarations as nullable too.
#
# When no observation covers the writer, the attribute keeps its untyped form
# and is marked, so the gap stays visible instead of becoming a compile error
# three files away.

require "compiler/crystal/syntax"
require "../generator/observation_types"
require "../generator/translation_notes"

module Railcar
  class AttributeTypes < Crystal::Transformer
    ATTRIBUTES = %w[property getter setter]

    @assigned = Set(String).new

    def initialize(@observations : ObservationTypes)
      @scope = [] of String
    end

    def transform(node : Crystal::ClassDef) : Crystal::ASTNode
      @scope << node.name.names.last
      # An attribute only needs a type when the class never assigns the
      # variable itself. If it does, Crystal infers the type from that
      # assignment, and an annotation from observed call sites would be a
      # wider union than the code actually builds -- which then rejects the
      # internal assignments.
      @assigned = assigned_ivars(node.body)
      node.body = node.body.transform(self)
      @scope.pop
      node
    end

    def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
      @scope << node.name.names.last
      node.body = node.body.transform(self)
      @scope.pop
      node
    end

    def transform(node : Crystal::Call) : Crystal::ASTNode
      node.obj = node.obj.try(&.transform(self))
      node.block = node.block.try(&.transform(self).as(Crystal::Block))

      unless ATTRIBUTES.includes?(node.name) && node.obj.nil?
        node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))
        return node
      end

      node.args = node.args.map do |arg|
        next arg unless arg.is_a?(Crystal::SymbolLiteral)
        name = symbol_name(arg.as(Crystal::SymbolLiteral))
        next arg if name.empty?
        next arg if @assigned.includes?("@#{name}")

        if type = observed_type(name)
          Crystal::TypeDeclaration.new(
            Crystal::Var.new(name),
            type_expression(nilable(type))).as(Crystal::ASTNode)
        else
          mark_untyped(node, name)
          arg
        end
      end

      node
    end

    # The writer is the authority: it is what callers pass.
    private def observed_type(name : String) : String?
      return nil if @scope.empty?
      class_name = @scope.join("::")
      @observations.first_param_type(class_name, "#{name}=") ||
        @observations.first_param_type(class_name, name)
    end

    private def nilable(type : String) : String
      type.includes?("Nil") ? type : "#{type} | Nil"
    end

    private def symbol_name(node : Crystal::SymbolLiteral) : String
      value = node.value
      value.starts_with?(':') ? value[1..] : value
    end

    private def mark_untyped(node : Crystal::Call, name : String) : Nil
      loc = node.location
      file = loc.try(&.filename).try(&.to_s) || ""
      note = Notes.record("AttributeType", file,
        loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
      Notes.tag(node, note)
    end

    # Instance variables assigned anywhere in this class body.
    private def assigned_ivars(node : Crystal::ASTNode?) : Set(String)
      names = Set(String).new
      collect_assigned(node, names)
      names
    end

    private def collect_assigned(node : Crystal::ASTNode?, names : Set(String)) : Nil
      return unless node
      case node
      when Crystal::Assign
        names << node.target.as(Crystal::InstanceVar).name if node.target.is_a?(Crystal::InstanceVar)
        collect_assigned(node.value, names)
      when Crystal::OpAssign
        names << node.target.as(Crystal::InstanceVar).name if node.target.is_a?(Crystal::InstanceVar)
        collect_assigned(node.value, names)
      when Crystal::MultiAssign
        node.targets.each { |t| names << t.as(Crystal::InstanceVar).name if t.is_a?(Crystal::InstanceVar) }
        node.values.each { |v| collect_assigned(v, names) }
      when Crystal::Expressions
        node.expressions.each { |e| collect_assigned(e, names) }
      when Crystal::If, Crystal::Unless
        collect_assigned(node.then, names); collect_assigned(node.else, names)
      when Crystal::While, Crystal::Until
        collect_assigned(node.body, names)
      when Crystal::Call
        collect_assigned(node.block.try(&.body), names)
      when Crystal::Block
        collect_assigned(node.body, names)
      when Crystal::Def
        collect_assigned(node.body, names)
      end
    end

    private def type_expression(type : String) : Crystal::ASTNode
      Crystal::Parser.parse(type).as(Crystal::ASTNode)
    rescue
      Crystal::Path.new("String")
    end
  end
end
