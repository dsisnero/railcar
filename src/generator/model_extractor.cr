# Extracts associations, validations, and other model declarations
# from Rails model files using Prism.

require "compiler/crystal/syntax"
require "../prism/bindings"
require "../prism/deserializer"
require "./prism_translator"

module Railcar
  record Association,
    kind : Symbol,          # :has_many, :belongs_to, :has_one
    name : String,          # :comments, :article
    options : Hash(String, String) = {} of String => String

  record Validation,
    field : String,
    kind : String,          # "presence", "length", etc.
    options : Hash(String, String) = {} of String => String

  # A single WHERE condition extracted from a scope query.
  # value_kind is one of "string", "integer", "bool", "nil", "param".
  record ScopeCondition,
    column : String,
    value_kind : String,
    value : String

  record ScopeOrder,
    column : String,
    direction : String = "ASC"

  # A Rails `scope :name, ->(args) { ... }` declaration. `body` keeps the
  # translated Crystal AST so the Crystal target can emit the original
  # expression, while conditions/orders/limit provide a target-neutral
  # query description for the other targets.
  record Scope,
    name : String,
    params : Array(String),
    body : Crystal::ASTNode,
    conditions : Array(ScopeCondition) = [] of ScopeCondition,
    orders : Array(ScopeOrder) = [] of ScopeOrder,
    limit : Int64? = nil,
    supported : Bool = true

  record ModelInfo,
    name : String,
    superclass : String,
    associations : Array(Association),
    validations : Array(Validation),
    scopes : Array(Scope) = [] of Scope

  class ModelExtractor
    def self.extract(source : String) : ModelInfo?
      ast = Prism.parse(source)
      stmts = ast.statements
      return nil unless stmts.is_a?(Prism::StatementsNode)

      find_class(stmts, source)
    end

    def self.extract_file(path : String) : ModelInfo?
      extract(File.read(path))
    end

    private def self.find_class(node : Prism::Node, source : String) : ModelInfo?
      case node
      when Prism::StatementsNode
        node.body.each do |child|
          result = find_class(child, source)
          return result if result
        end
      when Prism::ClassNode
        return parse_class(node, source)
      end
      nil
    end

    private def self.parse_class(klass : Prism::ClassNode, source : String) : ModelInfo
      name = klass.name

      superclass = case sc = klass.superclass
                   when Prism::ConstantReadNode then sc.name
                   when Prism::ConstantPathNode then sc.full_path
                   else "ApplicationRecord"
                   end

      associations = [] of Association
      validations = [] of Validation
      scopes = [] of Scope

      if body = klass.body
        stmts = body.is_a?(Prism::StatementsNode) ? body.body : [body]

        stmts.each do |stmt|
          next unless stmt.is_a?(Prism::CallNode)

          case stmt.name
          when "has_many"
            assoc = parse_association(:has_many, stmt)
            associations << assoc if assoc
          when "has_one"
            assoc = parse_association(:has_one, stmt)
            associations << assoc if assoc
          when "belongs_to"
            assoc = parse_association(:belongs_to, stmt)
            associations << assoc if assoc
          when "validates"
            parse_validates(stmt, validations)
          when "scope"
            scope = parse_scope(stmt, source)
            scopes << scope if scope
          end
        end
      end

      ModelInfo.new(name, superclass, associations, validations, scopes)
    end

    private def self.parse_scope(call : Prism::CallNode, source : String) : Scope?
      args = call.arg_nodes
      return nil if args.size < 2

      name = case arg = args[0]
             when Prism::SymbolNode then arg.value
             when Prism::StringNode then arg.value
             else return nil
             end

      translator = PrismTranslator.new(source)
      body_arg = translator.translate(args[1])

      params = [] of String
      body = case body_arg
             when Crystal::ProcLiteral
               defn = body_arg.def
               params = defn.args.map(&.name)
               defn.body
             when Crystal::Call
               # lambda { ... } / proc { ... }
               if block = body_arg.block
                 params = block.args.map(&.name)
                 block.body
               else
                 return nil
               end
             else
               return nil
             end

      conditions = [] of ScopeCondition
      orders = [] of ScopeOrder
      supported, limit = parse_scope_query(body, params, conditions, orders)
      Scope.new(name, params, body, conditions, orders, limit, supported)
    end

    # Walk a chained query expression such as
    #   where(published: true).order(created_at: :desc).limit(5)
    # and extract the supported relation operations.
    private def self.parse_scope_query(node : Crystal::ASTNode, params : Array(String),
                                       conditions : Array(ScopeCondition),
                                       orders : Array(ScopeOrder)) : {Bool, Int64?}
      # Unwrap single-statement expressions
      while node.is_a?(Crystal::Expressions) && node.as(Crystal::Expressions).expressions.size == 1
        node = node.as(Crystal::Expressions).expressions.first
      end

      return {false, nil} unless node.is_a?(Crystal::Call)

      chain = [] of Crystal::Call
      current : Crystal::ASTNode = node
      while current.is_a?(Crystal::Call)
        call = current.as(Crystal::Call)
        unless {"where", "order", "limit", "includes"}.includes?(call.name)
          return {false, nil}
        end
        chain << call
        obj = call.obj
        break unless obj
        current = obj
      end
      limit : Int64? = nil
      chain.reverse_each do |call|
        case call.name
        when "where"
          return {false, nil} unless parse_scope_where(call, params, conditions)
        when "order"
          return {false, nil} unless parse_scope_order(call, orders)
        when "limit"
          parsed = parse_scope_limit(call)
          return {false, nil} unless parsed
          limit = parsed
        when "includes"
          # Eager loading is an optimization; the other targets can safely
          # ignore it and return the filtered records.
        end
      end

      {true, limit}
    end

    private def self.parse_scope_where(call : Crystal::Call, params : Array(String),
                                       conditions : Array(ScopeCondition)) : Bool
      if named = call.named_args
        named.each do |na|
          parsed = parse_scope_value(na.value, params)
          return false unless parsed
          conditions << ScopeCondition.new(na.name, parsed[0], parsed[1])
        end
        return true unless named.empty?
      end

      if call.args.size == 1 && call.args[0].is_a?(Crystal::HashLiteral)
        call.args[0].as(Crystal::HashLiteral).entries.each do |entry|
          key = case k = entry.key
                when Crystal::StringLiteral then k.value
                when Crystal::SymbolLiteral then k.value
                else return false
                end
          parsed = parse_scope_value(entry.value, params)
          return false unless parsed
          conditions << ScopeCondition.new(key, parsed[0], parsed[1])
        end
        return true
      end

      # where("column = ?", value)
      if call.args.size == 2 && call.args[0].is_a?(Crystal::StringLiteral)
        sql = call.args[0].as(Crystal::StringLiteral).value
        if match = sql.match(/^\s*([a-zA-Z_][a-zA-Z0-9_]*)\s*=\s*\?\s*$/)
          parsed = parse_scope_value(call.args[1], params)
          return false unless parsed
          conditions << ScopeCondition.new(match[1], parsed[0], parsed[1])
          return true
        end
      end

      false
    end

    private def self.parse_scope_order(call : Crystal::Call, orders : Array(ScopeOrder)) : Bool
      if named = call.named_args
        named.each do |na|
          dir = case na.value
                when Crystal::SymbolLiteral then na.value.as(Crystal::SymbolLiteral).value.upcase
                when Crystal::StringLiteral then na.value.as(Crystal::StringLiteral).value.upcase
                else return false
                end
          orders << ScopeOrder.new(na.name, dir)
        end
        return true unless named.empty?
      end

      if call.args.size == 1
        arg = call.args[0]
        case arg
        when Crystal::StringLiteral
          parts = arg.value.split(",")
          parts.each do |part|
            tokens = part.strip.split(/\s+/)
            next if tokens.empty?
            col = tokens[0]
            dir = tokens[1]? ? tokens[1].upcase : "ASC"
            orders << ScopeOrder.new(col, dir)
          end
          return true
        when Crystal::SymbolLiteral
          orders << ScopeOrder.new(arg.value, "ASC")
          return true
        end
      end

      false
    end

    private def self.parse_scope_limit(call : Crystal::Call) : Int64?
      return nil unless call.args.size == 1
      arg = call.args[0]
      return nil unless arg.is_a?(Crystal::NumberLiteral)
      arg.value.gsub("_", "").to_i64?
    end

    private def self.parse_scope_value(node : Crystal::ASTNode, params : Array(String)) : {String, String}?
      case node
      when Crystal::StringLiteral then {"string", node.value}
      when Crystal::SymbolLiteral then {"string", node.value}
      when Crystal::NumberLiteral then {"integer", node.value.gsub("_", "")}
      when Crystal::BoolLiteral   then {"bool", node.value ? "true" : "false"}
      when Crystal::NilLiteral    then {"nil", "nil"}
      when Crystal::Var
        params.includes?(node.name) ? {"param", node.name} : nil
      else
        nil
      end
    end

    private def self.parse_association(kind : Symbol, call : Prism::CallNode) : Association?
      args = call.arg_nodes
      return nil if args.empty?

      name = case arg = args[0]
             when Prism::SymbolNode then arg.value
             else return nil
             end

      options = {} of String => String
      args[1..]?.try &.each do |arg|
        next unless arg.is_a?(Prism::KeywordHashNode)
        arg.elements.each do |el|
          next unless el.is_a?(Prism::AssocNode)
          key = case k = el.key
                when Prism::SymbolNode then k.value
                else next
                end
          val = case v = el.value_node
                when Prism::SymbolNode  then v.value
                when Prism::StringNode  then v.value
                when Prism::TrueNode   then "true"
                when Prism::FalseNode  then "false"
                else next
                end
          options[key] = val
        end
      end

      Association.new(kind, name, options)
    end

    private def self.parse_validates(call : Prism::CallNode, validations : Array(Validation))
      args = call.arg_nodes
      return if args.empty?

      field = case arg = args[0]
              when Prism::SymbolNode then arg.value
              else return
              end

      # Remaining args are keyword options specifying validation types
      args[1..]?.try &.each do |arg|
        next unless arg.is_a?(Prism::KeywordHashNode)
        arg.elements.each do |el|
          next unless el.is_a?(Prism::AssocNode)
          key = case k = el.key
                when Prism::SymbolNode then k.value
                else next
                end

          case key
          when "presence"
            if el.value_node.is_a?(Prism::TrueNode)
              validations << Validation.new(field, "presence")
            end
          when "length"
            opts = extract_hash_options(el.value_node)
            validations << Validation.new(field, "length", opts)
          when "format"
            validations << Validation.new(field, "format")
          when "uniqueness"
            validations << Validation.new(field, "uniqueness")
          when "numericality"
            validations << Validation.new(field, "numericality")
          when "inclusion"
            validations << Validation.new(field, "inclusion")
          end
        end
      end
    end

    private def self.extract_hash_options(node : Prism::Node) : Hash(String, String)
      options = {} of String => String
      case node
      when Prism::HashNode
        node.elements.each do |el|
          next unless el.is_a?(Prism::AssocNode)
          key = case k = el.key
                when Prism::SymbolNode then k.value
                else next
                end
          val = case v = el.value_node
                when Prism::IntegerNode then v.value.to_s
                when Prism::TrueNode   then "true"
                when Prism::FalseNode  then "false"
                when Prism::StringNode  then v.value
                when Prism::SymbolNode  then v.value
                else next
                end
          options[key] = val
        end
      end
      options
    end
  end
end
