# Filter: make parameter default values match the parameter's declared
# container type.
#
# Runtime observations and inferred signatures can narrow a parameter to a
# specific generic container (for example `Hash(Symbol, String | Int32)`),
# while the Ruby default value is an untyped empty hash constant such as
# `Const::EMPTY_HASH`, which translates to `Hash(Symbol, Railcar::Any)`.
# Crystal rejects the method outright because the default's type does not
# satisfy the restriction. Wrap such defaults in the same runtime coercion the
# call-site casts use so the default is built with the declared key/value
# types.

require "compiler/crystal/syntax"
require "./types"
require "../generator/translation_notes"

module Railcar
  class DefaultValueCasts < Crystal::Transformer
    @const_types = {} of String => String
    @gathered = false

    def before_transform(node : Crystal::ASTNode) : Nil
      return if @gathered
      @gathered = true
      collect_constants(node)
    end

    private def collect_constants(node : Crystal::ASTNode?) : Nil
      return unless node
      case node
      when Crystal::Expressions
        node.expressions.each { |e| collect_constants(e) }
      when Crystal::Assign
        if target = node.target.as?(Crystal::Path)
          if type = container_type(node.value)
            @const_types[target.names.join("::")] = type
            @const_types[target.names.last] = type
          end
        end
        collect_constants(node.value)
      when Crystal::ClassDef, Crystal::ModuleDef
        collect_constants(node.body)
      end
    end

    private def container_type(node : Crystal::ASTNode) : String?
      case node
      when Crystal::HashLiteral
        if of = node.of
          "Hash(#{of.key}, #{of.value})"
        elsif !node.entries.empty?
          keys = node.entries.compact_map { |e| Types.infer(e.key) }.uniq
          values = node.entries.compact_map { |e| Types.infer(e.value) }.uniq
          if !keys.empty? && !values.empty?
            "Hash(#{keys.join(" | ")}, #{values.join(" | ")})"
          end
        end
      when Crystal::ArrayLiteral
        if of = node.of
          "Array(#{of})"
        elsif !node.elements.empty?
          elements = node.elements.compact_map { |e| Types.infer(e) }.uniq
          "Array(#{elements.join(" | ")})" unless elements.empty?
        end
      when Crystal::Path
        @const_types[node.names.join("::")]? || @const_types[node.names.last]?
      when Crystal::Call
        if node.name == "freeze" && (obj = node.obj)
          container_type(obj)
        end
      end
    end

    def transform(node : Crystal::Def) : Crystal::ASTNode
      node.args.each do |arg|
        if restriction = arg.restriction
          if default = arg.default_value
            if actual = container_type(default)
              arg.default_value = coerce_default(default, restriction.to_s, actual)
            end
          end
        end
        arg.default_value = arg.default_value.try(&.transform(self))
      end
      node.body = node.body.transform(self)
      node.receiver = node.receiver.try(&.transform(self))
      node.double_splat = node.double_splat.try(&.transform(self))
      node.block_arg = node.block_arg.try(&.transform(self).as(Crystal::Arg))
      node
    end

    private def coerce_default(default : Crystal::ASTNode, restriction : String,
                               actual : String) : Crystal::ASTNode
      return default if Types.covers?(restriction, actual)
      parsed = Types.parse_type(restriction)
      return default unless parsed

      if actual.starts_with?("Hash(")
        if generic = find_generic(parsed, "Hash")
          key_type = generic.type_vars[0].to_s
          value_type = generic.type_vars[1].to_s
          key_node = Crystal::Parser.parse(key_type).as(Crystal::ASTNode)
          value_node = Crystal::Parser.parse(value_type).as(Crystal::ASTNode)
          if default.is_a?(Crystal::HashLiteral) && default.as(Crystal::HashLiteral).entries.empty?
            default.as(Crystal::HashLiteral).of = Crystal::HashLiteral::Entry.new(key_node, value_node)
            return default
          end
          coerced = Crystal::Call.new(
            Crystal::Path.new(["Railcar"]).as(Crystal::ASTNode),
            "__to_hash",
            [default, key_node, value_node] of Crystal::ASTNode)
          coerced.at(default)
          Notes.record("DefaultArgumentCast", "", 0, 0)
          return coerced.as(Crystal::ASTNode)
        end
      elsif actual.starts_with?("Array(")
        if generic = find_generic(parsed, "Array")
          element = generic.type_vars[0].to_s
          element_node = Crystal::Parser.parse(element).as(Crystal::ASTNode)
          if default.is_a?(Crystal::ArrayLiteral) && default.as(Crystal::ArrayLiteral).elements.empty?
            default.as(Crystal::ArrayLiteral).of = element_node
            return default
          end
          coerced = Crystal::Call.new(
            Crystal::Path.new(["Railcar"]).as(Crystal::ASTNode),
            "__to_array",
            [default, element_node] of Crystal::ASTNode)
          coerced.at(default)
          Notes.record("DefaultArgumentCast", "", 0, 0)
          return coerced.as(Crystal::ASTNode)
        end
      end
      default
    rescue
      default
    end

    private def find_generic(node : Crystal::ASTNode, name : String) : Crystal::Generic?
      case node
      when Crystal::Generic
        node.name.to_s == name ? node : nil
      when Crystal::Union
        node.types.each do |member|
          if found = find_generic(member, name)
            return found
          end
        end
        nil
      end
    end
  end
end
