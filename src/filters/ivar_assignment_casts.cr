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
require "../generator/prelude"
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
      if element = array_element_type(type)
        element_node = Crystal::Parser.parse(element).as(Crystal::ASTNode)
        if array = value.as?(Crystal::ArrayLiteral)
          if array.elements.empty?
            array.of = element_node
            return value
          end
          if array.of && array.of.to_s == element
            return value
          end
        end
        note = Notes.record("IvarAssignmentCast", "", 0, 0)
        coerced = Crystal::Call.new(
          Crystal::Path.new(["Railcar"]).as(Crystal::ASTNode),
          "__to_array",
          [value, element_node] of Crystal::ASTNode)
        Notes.tag(coerced, note)
        return coerced.as(Crystal::ASTNode)
      end
      if (kv = hash_key_value(type, mixed_ok: value.is_a?(Crystal::HashLiteral)))
        key_node = Crystal::Parser.parse(kv[0]).as(Crystal::ASTNode)
        value_node = Crystal::Parser.parse(kv[1]).as(Crystal::ASTNode)
        return value if value.is_a?(Crystal::Call) && value.as(Crystal::Call).name == "__to_hash"
        if value.is_a?(Crystal::HashLiteral) && value.as(Crystal::HashLiteral).entries.empty?
          value.as(Crystal::HashLiteral).of = Crystal::HashLiteral::Entry.new(key_node, value_node)
          return value
        end
        note = Notes.record("IvarAssignmentCast", "", 0, 0)
        coerced = Crystal::Call.new(
          Crystal::Path.new(["Railcar"]).as(Crystal::ASTNode),
          "__to_hash",
          [value, key_node, value_node] of Crystal::ASTNode)
        Notes.tag(coerced, note)
        return coerced.as(Crystal::ASTNode)
      end
      return value if obvious_value?(value)
      if actual = Types.infer(value)
        return value if Types.covers?(type, actual)
      end
      return value if value.is_a?(Crystal::Cast) || value.is_a?(Crystal::NilableCast)

      note = Notes.record("IvarAssignmentCast", "", 0, 0)
      cast = Crystal::Cast.new(value, Crystal::Parser.parse(type).as(Crystal::ASTNode))
      cast.at(value)
      Notes.tag(cast, note)
      cast.as(Crystal::ASTNode)
    rescue ex
      value
    end

    private def array_element_type(type : String) : String?
      parsed = Types.parse_type(type)
      return nil unless parsed
      collect_array_element(parsed)
    rescue
      nil
    end

    private def collect_array_element(node : Crystal::ASTNode) : String?
      case node
      when Crystal::Generic
        if node.name.to_s == "Array" && node.type_vars.size == 1
          return node.type_vars[0].to_s
        end
        nil
      when Crystal::Union
        matches = node.types.compact_map { |member| collect_array_element(member) }.uniq
        matches.size == 1 ? matches.first : nil
      else
        nil
      end
    end

    private def hash_key_value(type : String, mixed_ok : Bool = false) : {String, String}?
      pairs = [] of {String, String}
      node = Types.parse_type(type)
      return nil unless node
      return nil unless mixed_ok || container_only?(node, "Hash")
      collect_hash_pairs(node, pairs)
      return nil if pairs.empty?
      pairs.find { |key, value| key != Railcar::Prelude::ANY && value != Railcar::Prelude::ANY } || pairs.first
    rescue
      nil
    end

    private def container_only?(node : Crystal::ASTNode, kind : String) : Bool
      members = node.is_a?(Crystal::Union) ? node.as(Crystal::Union).types : [node]
      members.all? do |member|
        case member
        when Crystal::Generic
          member.name.to_s == kind
        when Crystal::Path
          text = member.to_s
          text == "Nil" || text == Railcar::Prelude::ANY
        else
          false
        end
      end
    end

    private def collect_hash_pairs(node : Crystal::ASTNode, result : Array({String, String})) : Nil
      case node
      when Crystal::Union
        node.types.each { |member| collect_hash_pairs(member, result) }
      when Crystal::Generic
        if node.name.to_s == "Hash" && node.type_vars.size == 2
          result << {node.type_vars[0].to_s, node.type_vars[1].to_s}
        end
      end
    end

    private def obvious_value?(node : Crystal::ASTNode) : Bool
      case node
      when Crystal::NilLiteral, Crystal::BoolLiteral, Crystal::NumberLiteral,
           Crystal::CharLiteral, Crystal::StringLiteral, Crystal::SymbolLiteral,
           Crystal::ArrayLiteral, Crystal::HashLiteral, Crystal::StringInterpolation,
           Crystal::Path, Crystal::InstanceVar, Crystal::Self
        true
      else
        false
      end
    end
  end
end
