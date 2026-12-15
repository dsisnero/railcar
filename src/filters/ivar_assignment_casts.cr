# Filter: cast assignments to explicitly annotated instance variables.
#
# Runtime observations describe a parameter as one type for every value that
# flows through it. `Cell#initialize(options)` receives a Hash whose values are
# a union of String, Int32, Symbol, Terminal::Table and Nil, so
# `@table = options.fetch(:table)` has that whole union as its inferred type,
# while the annotation (and every later use) says @table is Terminal::Table.
# Ruby narrows by key at runtime; Crystal cannot, so the assignment needs a
# runtime-checked downcast to the declared type.
#
# Only assignments whose target has an explicit `@name : Type` declaration are
# touched, and only when the value is not already a literal/local that is
# obviously in range. Every cast is marked, like ArgumentCasts, because it is a
# place where the port stopped proving the type statically.
#
# `@name, other = ...` multi-assignments are left alone for now; the Cell
# `@value, options = options, {}` branch is handled by the annotation itself.

require "compiler/crystal/syntax"
require "../generator/translation_notes"
require "./types"

module Railcar
  class IvarAssignmentCasts < Crystal::Transformer
    @scope = [] of String
    @declared = {} of String => String

    def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
      node.name.names.each { |part| @scope << part }
      node.body = node.body.transform(self)
      node.name.names.size.times { @scope.pop }
      node
    end

    def transform(node : Crystal::ClassDef) : Crystal::ASTNode
      node.name.names.each { |part| @scope << part }
      collect_declarations(node)
      node.body = node.body.transform(self)
      node.name.names.size.times { @scope.pop }
      node
    end

    private def collect_declarations(node : Crystal::ClassDef) : Nil
      statements = case body = node.body
                   when Crystal::Expressions then body.expressions
                   else                           [body]
                   end
      statements.each do |statement|
        next unless statement.is_a?(Crystal::TypeDeclaration)
        declaration = statement.as(Crystal::TypeDeclaration)
        target = declaration.var
        next unless target.is_a?(Crystal::InstanceVar)
        @declared[target.as(Crystal::InstanceVar).name] = declaration.declared_type.to_s
      end
    end

    def transform(node : Crystal::Assign) : Crystal::ASTNode
      node.value = node.value.transform(self)
      target = node.target
      if target.is_a?(Crystal::InstanceVar)
        name = target.as(Crystal::InstanceVar).name
        if type = @declared[name]?
          node.value = cast_value(node.value, type)
        end
      else
        node.target = target.transform(self)
      end
      node
    end

    private def cast_value(value : Crystal::ASTNode, type : String) : Crystal::ASTNode
      return value if type == Railcar::Prelude::ANY
      return value if obvious_value?(value)
      if actual = Types.infer(value)
        return value if Types.covers?(type, actual)
      end
      return value if value.is_a?(Crystal::Cast) || value.is_a?(Crystal::NilableCast)

      note = Notes.record("IvarAssignmentCast", "", 0, 0)
      cast = Crystal::Cast.new(value, Crystal::Parser.parse(type).as(Crystal::ASTNode))
      Notes.tag(cast, note)
      cast.as(Crystal::ASTNode)
    rescue ex
      value
    end

    private def obvious_value?(node : Crystal::ASTNode) : Bool
      case node
      when Crystal::NilLiteral, Crystal::BoolLiteral, Crystal::NumberLiteral,
           Crystal::CharLiteral, Crystal::StringLiteral, Crystal::SymbolLiteral,
           Crystal::ArrayLiteral, Crystal::HashLiteral, Crystal::StringInterpolation,
           Crystal::Var, Crystal::Path, Crystal::InstanceVar, Crystal::Self
        true
      else
        false
      end
    end
  end
end
