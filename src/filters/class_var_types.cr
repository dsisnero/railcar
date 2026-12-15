# Filter: declare the type of a class variable whose initializer is a
# heterogeneous literal.
#
# Crystal cannot infer a class-variable type from a mixed Hash/Array literal:
#
#   @@operators = { "==" => ->(...) { ... }, "<" => :< }
#   # must be Hash(String, Symbol), not Hash(String, Proc(...) | Symbol)
#
# Crystal's class-variable inference takes the first literal entry's type and
# then rejects the rest. Computing the full union here and emitting a typed
# declaration (`@@x : Hash(K, V) = ...`) lets the declaration keep its exact
# inferred type instead of failing to compile.

require "compiler/crystal/syntax"
require "./types"

module Railcar
  class ClassVarTypes < Crystal::Transformer
    @return_types = {} of String => String
    @scanned = false

    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      scan_returns(node) unless @scanned
      super
    end

    def transform(node : Crystal::ClassDef) : Crystal::ASTNode
      node.body = rewrite_body(node.body)
      node.body = node.body.transform(self)
      node
    end

    def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
      node.body = rewrite_body(node.body)
      node.body = node.body.transform(self)
      node
    end

    private def scan_returns(node : Crystal::ASTNode) : Nil
      @scanned = true
      collector = ReturnTypeCollector.new
      node.accept(collector)
      collector.types.each do |name, type|
        existing = @return_types[name]?
        if existing
          @return_types.delete(name) if existing != type
        else
          @return_types[name] = type
        end
      end
    end

    private class ReturnTypeCollector < Crystal::Visitor
      getter types = {} of String => String

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Def)
        name = node.name
        return true if name.empty? || name == "->"
        if type = Types.infer(node.body)
          existing = @types[name]?
          @types[name] = type unless existing && existing != type
          @types.delete(name) if existing && existing != type
        end
        true
      end
    end

    private def rewrite_body(body : Crystal::ASTNode) : Crystal::ASTNode
      if body.is_a?(Crystal::Expressions)
        body.as(Crystal::Expressions).expressions = body.as(Crystal::Expressions).expressions.map do |statement|
          rewrite_statement(statement)
        end
        body
      else
        rewrite_statement(body)
      end
    end

    private def rewrite_statement(statement : Crystal::ASTNode) : Crystal::ASTNode
      return statement unless statement.is_a?(Crystal::Assign)
      assign = statement.as(Crystal::Assign)
      target = assign.target
      return statement unless target.is_a?(Crystal::ClassVar)
      value = assign.value
      return statement unless value.is_a?(Crystal::HashLiteral) || value.is_a?(Crystal::ArrayLiteral)
      type = type_of(value)
      return statement unless type
      declared = Types.parse_type(type)
      return statement unless declared
      declaration = Crystal::TypeDeclaration.new(target, declared, value)
      declaration.location = assign.location
      declaration.as(Crystal::ASTNode)
    end

    private def type_of(node : Crystal::ASTNode) : String?
      case node
      when Crystal::HashLiteral
        hash = node.as(Crystal::HashLiteral)
        return nil if hash.entries.empty?
        keys = [] of String
        values = [] of String
        hash.entries.each do |entry|
          key_type = type_of(entry.key)
          value_type = type_of(entry.value)
          return nil unless key_type && value_type
          keys << key_type.not_nil!
          values << value_type.not_nil!
        end
        "Hash(#{keys.uniq.join(" | ")}, #{values.uniq.join(" | ")})"
      when Crystal::ArrayLiteral
        array = node.as(Crystal::ArrayLiteral)
        return nil if array.elements.empty?
        elements = [] of String
        array.elements.each do |element|
          type = type_of(element)
          return nil unless type
          elements << type
        end
        "Array(#{elements.uniq.join(" | ")})"
      when Crystal::ProcLiteral
        proc_literal = node.as(Crystal::ProcLiteral)
        args = [] of String
        proc_literal.def.args.each do |arg|
          restriction = arg.restriction.try(&.to_s)
          return nil unless restriction
          args << restriction
        end
        output = Types.infer(proc_literal.def.body, @return_types)
        return nil unless output
        "Proc(#{args.join(", ")}#{args.empty? ? "" : ", "}#{output})"
      when Crystal::SymbolLiteral                               then "Symbol"
      when Crystal::StringLiteral, Crystal::StringInterpolation then "String"
      when Crystal::BoolLiteral                                 then "Bool"
      when Crystal::NilLiteral                                  then "Nil"
      when Crystal::CharLiteral                                 then "Char"
      when Crystal::NumberLiteral
        Types.number_type(node.as(Crystal::NumberLiteral))
      when Crystal::Cast
        node.as(Crystal::Cast).to.to_s
      else
        Types.infer(node, @return_types)
      end
    end
  end
end
