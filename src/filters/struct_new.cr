# Filter: turn `Point = Struct.new(:x, :y) do ... end` into a Crystal class.
#
# Ruby's Struct.new creates a mutable value class with accessors, positional or
# keyword initialization, equality, members/to_a/to_h/values. Crystal's struct
# requires typed fields, and Ruby gives no types, so the generated class is
# generic over its members:
#
#   class Point(T0, T1)
#     def initialize(x : T0, y : T1)
#       @x = x
#       @y = y
#     end
#     ...
#   end
#
# `Point.new(3, 4)` infers T0 = T1 = Int32, so methods in the Struct block
# (`x * x + y * y`) type-check concretely against the instantiated class.
# keyword_init: true becomes a named-argument initializer. Struct.members,
# #values, #to_a, #to_h and == are generated to match Ruby; #to_h is a
# NamedTuple because its inspect formatting matches Ruby's Hash for symbol keys.

require "compiler/crystal/syntax"

module Railcar
  class StructNew < Crystal::Transformer
    def transform(node : Crystal::Assign) : Crystal::ASTNode
      target = node.target
      value = node.value
      return transform_children(node) unless target.is_a?(Crystal::Path) && value.is_a?(Crystal::Call)

      call = value.as(Crystal::Call)
      receiver = call.obj
      is_struct = receiver.is_a?(Crystal::Path) &&
                  receiver.as(Crystal::Path).names.last == "Struct"
      return transform_children(node) unless is_struct && call.name == "new"

      build_class(target.as(Crystal::Path), call)
    end

    private def transform_children(node : Crystal::Assign) : Crystal::ASTNode
      node.target = node.target.transform(self)
      node.value = node.value.transform(self)
      node
    end

    private def build_class(name : Crystal::Path, call : Crystal::Call) : Crystal::ClassDef
      members = [] of String
      call.args.each do |arg|
        members << arg.as(Crystal::SymbolLiteral).value if arg.is_a?(Crystal::SymbolLiteral)
      end
      keyword_init = false
      if named = call.named_args
        named.each do |argument|
          next unless argument.name == "keyword_init"
          keyword_init = !argument.value.is_a?(Crystal::BoolLiteral) ||
                         argument.value.as(Crystal::BoolLiteral).value
        end
      end

      type_vars = (0...members.size).map { |i| "T#{i}" }
      path_for = ->(type_name : String) { Crystal::Path.new(type_name).as(Crystal::ASTNode) }
      statements = [] of Crystal::ASTNode

      members.each_with_index do |member, index|
        tvar = type_vars[index]
        statements << Crystal::Def.new(member, [] of Crystal::Arg,
          body: Crystal::InstanceVar.new("@#{member}")).as(Crystal::ASTNode)

        setter_arg = Crystal::Arg.new("value", restriction: path_for.call(tvar))
        statements << Crystal::Def.new("#{member}=", [setter_arg],
          body: Crystal::Assign.new(
            Crystal::InstanceVar.new("@#{member}"),
            Crystal::Var.new("value"))).as(Crystal::ASTNode)
      end

      init_args = [] of Crystal::Arg
      init_body = [] of Crystal::ASTNode
      init_args << Crystal::Arg.new("") if keyword_init
      members.each_with_index do |member, index|
        init_args << Crystal::Arg.new(member, restriction: path_for.call(type_vars[index]))
        init_body << Crystal::Assign.new(
          Crystal::InstanceVar.new("@#{member}"),
          Crystal::Var.new(member)).as(Crystal::ASTNode)
      end
      init_body_node = if init_body.empty?
                         Crystal::Nop.new.as(Crystal::ASTNode)
                       else
                         Crystal::Expressions.new(init_body)
                       end
      statements << Crystal::Def.new("initialize", init_args,
        body: init_body_node,
        splat_index: keyword_init ? 0 : nil).as(Crystal::ASTNode)

      members_array = if members.empty?
                        Crystal::ArrayLiteral.new([] of Crystal::ASTNode,
                          of: Crystal::Path.new("Symbol")).as(Crystal::ASTNode)
                      else
                        Crystal::ArrayLiteral.new(members.map { |m|
                          Crystal::SymbolLiteral.new(m).as(Crystal::ASTNode)
                        }).as(Crystal::ASTNode)
                      end
      statements << Crystal::Def.new("members", [] of Crystal::Arg,
        body: members_array,
        receiver: Crystal::Var.new("self")).as(Crystal::ASTNode)

      values_array = if members.empty?
                       Crystal::ArrayLiteral.new([] of Crystal::ASTNode,
                         of: Crystal::Path.new("Nil")).as(Crystal::ASTNode)
                     else
                       Crystal::ArrayLiteral.new(members.map { |m|
                         Crystal::InstanceVar.new("@#{m}").as(Crystal::ASTNode)
                       }).as(Crystal::ASTNode)
                     end
      statements << Crystal::Def.new("values", [] of Crystal::Arg,
        body: values_array.clone).as(Crystal::ASTNode)
      statements << Crystal::Def.new("to_a", [] of Crystal::Arg,
        body: Crystal::Call.new(nil, "values")).as(Crystal::ASTNode)

      entries = members.map do |m|
        Crystal::NamedTupleLiteral::Entry.new(m, Crystal::InstanceVar.new("@#{m}").as(Crystal::ASTNode))
      end
      statements << Crystal::Def.new("to_h", [] of Crystal::Arg,
        body: Crystal::NamedTupleLiteral.new(entries)).as(Crystal::ASTNode)

      equality = members.map do |m|
        Crystal::Call.new(
          Crystal::InstanceVar.new("@#{m}"),
          "==",
          [Crystal::Call.new(Crystal::Var.new("other"), m).as(Crystal::ASTNode)]).as(Crystal::ASTNode)
      end
      eq_body = if equality.empty?
                  Crystal::BoolLiteral.new(true).as(Crystal::ASTNode)
                else
                  equality.reduce { |a, b| Crystal::And.new(a, b).as(Crystal::ASTNode) }
                end
      statements << Crystal::Def.new("==", [
        Crystal::Arg.new("other", restriction: Crystal::Self.new),
      ], body: eq_body).as(Crystal::ASTNode)

      if block = call.block
        body = block.body
        if body.is_a?(Crystal::Expressions)
          body.as(Crystal::Expressions).expressions.each { |e| statements << e }
        elsif !body.is_a?(Crystal::Nop)
          statements << body.as(Crystal::ASTNode)
        end
      end

      klass = Crystal::ClassDef.new(
        name.clone,
        body: Crystal::Expressions.new(statements),
        type_vars: type_vars)
      klass.location = name.location
      klass
    end
  end
end
