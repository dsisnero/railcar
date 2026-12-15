# Filter: lower Ruby Struct.new and Data.define constants.
#
# Ruby's Struct.new creates a mutable class; Data.define creates an immutable
# value object (both can carry a block of instance methods). Crystal gives no
# field types in Ruby, so both are generic over their members:
#
#   Point = Struct.new(:x, :y)      ->  record(Point(T0, T1), x : T0, y : T1)
#   Point = Data.define(:x, :y)     ->  record(Point(T0, T1), x : T0, y : T1)
#
# `record` is Crystal's struct macro: it provides getters, equality and an
# initializer, and its block is the natural place for the generated helpers
# (members, to_a, to_h, deconstruct, with) and the Ruby block's own methods.
# Data.define is always emitted as a record/struct and never gets setters.
#
# A Struct that is mutated anywhere in the translation unit (`p.x = ...`,
# including `p[:x] = ...`) becomes a regular generic class instead: Crystal
# structs have value semantics, while a Ruby Struct is a reference object, so
# aliasing mutations only behave identically when it is a class. Mutations
# hidden from the local scan (dynamic dispatch, another file) can still make a
# struct choice observable; the scan errs toward class whenever a member setter
# name appears.
#
# keyword_init: true (and Data's optional keyword constructor) adds a named
# overload of initialize on top of record's positional one.

require "compiler/crystal/syntax"

module Railcar
  class StructNew < Crystal::Transformer
    @setter_members = Set(String).new
    @index_setters = Set(String).new
    @scanned = false

    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      scan_mutations(node) unless @scanned
      node.expressions = node.expressions.map { |e| e.transform(self).as(Crystal::ASTNode) }
      node
    end

    def transform(node : Crystal::Assign) : Crystal::ASTNode
      target = node.target
      value = node.value
      unless target.is_a?(Crystal::Path) && value.is_a?(Crystal::Call)
        return transform_children(node)
      end

      call = value.as(Crystal::Call)
      receiver = call.obj
      receiver_name = receiver.is_a?(Crystal::Path) ? receiver.as(Crystal::Path).names.last : nil
      kind = case receiver_name
             when "Struct" then call.name == "new" ? :struct : nil
             when "Data"   then call.name == "define" ? :data : nil
             end
      return transform_children(node) unless kind

      members = [] of String
      keyword_mode = :auto
      call.args.each do |arg|
        members << arg.as(Crystal::SymbolLiteral).value if arg.is_a?(Crystal::SymbolLiteral)
      end
      if named = call.named_args
        named.each do |argument|
          next unless argument.name == "keyword_init"
          value = argument.value
          if value.is_a?(Crystal::BoolLiteral)
            keyword_mode = value.as(Crystal::BoolLiteral).value ? :keyword : :positional
          else
            keyword_mode = :auto
          end
        end
      end

      if kind == :data || !struct_mutated?(members)
        build_record(target.as(Crystal::Path), call, members, keyword_mode, kind == :data)
      else
        build_class(target.as(Crystal::Path), call, members, keyword_mode)
      end
    end

    private def transform_children(node : Crystal::Assign) : Crystal::ASTNode
      node.target = node.target.transform(self)
      node.value = node.value.transform(self)
      node
    end

    # Find member setters and symbol-index setters anywhere in the program.
    private def scan_mutations(node : Crystal::ASTNode) : Nil
      @scanned = true
      finder = MutationFinder.new
      node.accept(finder)
      @setter_members = finder.setter_members
      @index_setters = finder.index_setters
    end

    private def struct_mutated?(members : Array(String)) : Bool
      members.any? do |member|
        @setter_members.includes?(member) || @index_setters.includes?(member)
      end
    end

    private class MutationFinder < Crystal::Visitor
      @setter_members = Set(String).new
      @index_setters = Set(String).new

      def setter_members : Set(String)
        @setter_members
      end

      def index_setters : Set(String)
        @index_setters
      end

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Call)
        name = node.name
        if name == "[]=" && (key = node.args.first?)
          if key.is_a?(Crystal::SymbolLiteral)
            @index_setters << key.as(Crystal::SymbolLiteral).value
          end
        elsif name.size > 1 && name.ends_with?("=") &&
              name.matches?(/\A[a-z_]\w*=\z/)
          @setter_members << name[0...-1]
        end
        true
      end
    end

    # Helpers shared between record and class output ----------------------

    private def path_for(type_name : String) : Crystal::ASTNode
      Crystal::Path.new(type_name).as(Crystal::ASTNode)
    end

    private def getter(member : String) : Crystal::Def
      Crystal::Def.new(member, [] of Crystal::Arg,
        body: Crystal::InstanceVar.new("@#{member}"))
    end

    private def setter(member : String, tvar : String) : Crystal::Def
      arg = Crystal::Arg.new("value", restriction: path_for(tvar))
      Crystal::Def.new("#{member}=", [arg],
        body: Crystal::Assign.new(
          Crystal::InstanceVar.new("@#{member}"),
          Crystal::Var.new("value")))
    end

    private def initializer(members : Array(String), type_vars : Array(String),
                            keyword_init : Bool) : Crystal::Def
      args = [] of Crystal::Arg
      body = [] of Crystal::ASTNode
      args << Crystal::Arg.new("") if keyword_init
      members.each_with_index do |member, index|
        args << Crystal::Arg.new(member, restriction: path_for(type_vars[index]))
        body << Crystal::Assign.new(
          Crystal::InstanceVar.new("@#{member}"),
          Crystal::Var.new(member)).as(Crystal::ASTNode)
      end
      body_node = body.empty? ? Crystal::Nop.new.as(Crystal::ASTNode) : Crystal::Expressions.new(body)
      Crystal::Def.new("initialize", args, body: body_node,
        splat_index: keyword_init ? 0 : nil)
    end

    private def members_array(members : Array(String)) : Crystal::ASTNode
      if members.empty?
        Crystal::ArrayLiteral.new([] of Crystal::ASTNode,
          of: Crystal::Path.new("Symbol")).as(Crystal::ASTNode)
      else
        Crystal::ArrayLiteral.new(members.map { |m|
          Crystal::SymbolLiteral.new(m).as(Crystal::ASTNode)
        }).as(Crystal::ASTNode)
      end
    end

    private def values_array(members : Array(String)) : Crystal::ASTNode
      if members.empty?
        Crystal::ArrayLiteral.new([] of Crystal::ASTNode,
          of: Crystal::Path.new("Nil")).as(Crystal::ASTNode)
      else
        Crystal::ArrayLiteral.new(members.map { |m|
          Crystal::InstanceVar.new("@#{m}").as(Crystal::ASTNode)
        }).as(Crystal::ASTNode)
      end
    end

    private def to_h_method(members : Array(String)) : Crystal::Def
      entries = members.map do |m|
        Crystal::NamedTupleLiteral::Entry.new(m, Crystal::InstanceVar.new("@#{m}").as(Crystal::ASTNode))
      end
      Crystal::Def.new("to_h", [] of Crystal::Arg,
        body: Crystal::NamedTupleLiteral.new(entries))
    end

    private def equality_method(members : Array(String)) : Crystal::Def
      equality = members.map do |m|
        Crystal::Call.new(
          Crystal::InstanceVar.new("@#{m}"),
          "==",
          [Crystal::Call.new(Crystal::Var.new("other"), m).as(Crystal::ASTNode)]).as(Crystal::ASTNode)
      end
      body = if equality.empty?
               Crystal::BoolLiteral.new(true).as(Crystal::ASTNode)
             else
               equality.reduce { |a, b| Crystal::And.new(a, b).as(Crystal::ASTNode) }
             end
      Crystal::Def.new("==", [
        Crystal::Arg.new("other", restriction: Crystal::Self.new),
      ], body: body)
    end

    private def with_method(members : Array(String), type_vars : Array(String)) : Crystal::Def
      args = [Crystal::Arg.new("")] # keyword separator
      call_args = [] of Crystal::ASTNode
      members.each_with_index do |member, index|
        args << Crystal::Arg.new(member,
          restriction: path_for(type_vars[index]),
          default_value: Crystal::InstanceVar.new("@#{member}"))
        call_args << Crystal::Var.new(member).as(Crystal::ASTNode)
      end
      # `self.class` keeps the generic instantiation, so `.new` returns the
      # same Point(T0, T1) with the overridden fields.
      constructor = Crystal::Call.new(
        Crystal::Call.new(Crystal::Var.new("self"), "class"),
        "new", call_args)
      Crystal::Def.new("with", args, body: constructor, splat_index: 0)
    end

    private def block_methods(call : Crystal::Call) : Array(Crystal::ASTNode)
      methods = [] of Crystal::ASTNode
      if block = call.block
        body = block.body
        if body.is_a?(Crystal::Expressions)
          body.as(Crystal::Expressions).expressions.each { |e| methods << e }
        elsif !body.is_a?(Crystal::Nop)
          methods << body.as(Crystal::ASTNode)
        end
      end
      methods
    end

    # Data.define and unmutated Struct.new -> Crystal `record` macro -----

    private def build_record(name : Crystal::Path, call : Crystal::Call,
                             members : Array(String), keyword_mode : Symbol,
                             is_data : Bool) : Crystal::ASTNode
      type_vars = (0...members.size).map { |i| "T#{i}" }
      generic = Crystal::Generic.new(name.clone,
        type_vars.map { |tv| Crystal::Path.new(tv).as(Crystal::ASTNode) }.to_a)
      args = [] of Crystal::ASTNode
      args << generic.as(Crystal::ASTNode)
      members.each_with_index do |member, index|
        declaration = Crystal::TypeDeclaration.new(
          Crystal::Var.new(member),
          Crystal::Path.new(type_vars[index]).as(Crystal::ASTNode))
        args << declaration.as(Crystal::ASTNode)
      end

      helpers = [] of Crystal::ASTNode
      keyword_allowed = is_data || keyword_mode != :positional
      if keyword_allowed
        helpers << initializer(members, type_vars, true).as(Crystal::ASTNode)
      end
      helpers << Crystal::Def.new("members", [] of Crystal::Arg,
        body: members_array(members)).as(Crystal::ASTNode)
      helpers << Crystal::Def.new("members", [] of Crystal::Arg,
        body: members_array(members),
        receiver: Crystal::Var.new("self")).as(Crystal::ASTNode)
      helpers << to_h_method(members).as(Crystal::ASTNode)
      if is_data
        helpers << Crystal::Def.new("deconstruct", [] of Crystal::Arg,
          body: values_array(members)).as(Crystal::ASTNode)
        helpers << Crystal::Def.new("deconstruct_keys", [
          Crystal::Arg.new("keys"),
        ], body: Crystal::Call.new(nil, "to_h")).as(Crystal::ASTNode)
        helpers << with_method(members, type_vars).as(Crystal::ASTNode)
      else
        values = Crystal::Def.new("values", [] of Crystal::Arg,
          body: values_array(members))
        helpers << values.as(Crystal::ASTNode)
        helpers << Crystal::Def.new("to_a", [] of Crystal::Arg,
          body: Crystal::Call.new(nil, "values")).as(Crystal::ASTNode)
      end

      body = Crystal::Expressions.new(helpers + block_methods(call))
      block = Crystal::Block.new(args: [] of Crystal::Var, body: body)
      result = Crystal::Call.new(nil, "record", args, block: block)
      result.location = name.location
      result
    end

    # Mutated Struct.new -> generic Crystal class (reference semantics) ----

    private def build_class(name : Crystal::Path, call : Crystal::Call,
                            members : Array(String), keyword_mode : Symbol) : Crystal::ClassDef
      type_vars = (0...members.size).map { |i| "T#{i}" }
      statements = [] of Crystal::ASTNode

      members.each_with_index do |member, index|
        statements << getter(member).as(Crystal::ASTNode)
        statements << setter(member, type_vars[index]).as(Crystal::ASTNode)
      end
      unless keyword_mode == :keyword
        statements << initializer(members, type_vars, false).as(Crystal::ASTNode)
      end
      unless keyword_mode == :positional
        statements << initializer(members, type_vars, true).as(Crystal::ASTNode)
      end

      statements << Crystal::Def.new("members", [] of Crystal::Arg,
        body: members_array(members),
        receiver: Crystal::Var.new("self")).as(Crystal::ASTNode)
      statements << Crystal::Def.new("values", [] of Crystal::Arg,
        body: values_array(members)).as(Crystal::ASTNode)
      statements << Crystal::Def.new("to_a", [] of Crystal::Arg,
        body: Crystal::Call.new(nil, "values")).as(Crystal::ASTNode)
      statements << to_h_method(members).as(Crystal::ASTNode)
      statements << equality_method(members).as(Crystal::ASTNode)
      block_methods(call).each { |m| statements << m }

      klass = Crystal::ClassDef.new(
        name.clone,
        body: Crystal::Expressions.new(statements),
        type_vars: type_vars)
      klass.location = name.location
      klass
    end
  end
end
