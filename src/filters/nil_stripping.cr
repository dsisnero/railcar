# Filter: give instance variables a nil starting value, and strip that nil at
# reads.
#
# Two halves of the same problem. Ruby instance variables exist from first
# assignment and are nil before it; a variable assigned on only one branch is
# still nil on the other:
#
#   def initialize(options)
#     @value, options = options, {} unless Hash === options
#   end
#
# Crystal needs the type before any branch runs, so it cannot infer this
# ("can't infer the type of instance variable '@value'"). Assigning nil first
# makes the variable `T | Nil`, which is exactly Ruby's meaning.
#
# The second half follows from the first: a nilable variable cannot be used as a
# receiver, so `@data[key]` becomes `@data.not_nil![key]`. Ruby would raise
# NoMethodError on that same nil, so no working program changes behaviour; but
# each insertion is marked, because it is a place worth a human look.
#
# "Unconditionally assigned" means a direct statement at the top level of
# initialize. Anything assigned only inside a conditional counts as nullable,
# which is why this pass owns both halves rather than leaving the question to
# two different definitions.

require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class NilStripping < Crystal::Transformer
    def transform(node : Crystal::ClassDef) : Crystal::ASTNode
      assigned = Set(String).new
      in_initialize = Set(String).new
      initializer = nil

      if body = node.body.as?(Crystal::Expressions)
        body.expressions.each do |statement|
          next unless statement.is_a?(Crystal::Def)
          definition = statement.as(Crystal::Def)
          initializer = definition if definition.name == "initialize"
          Gather.new(assigned).walk(definition.body)
          Gather.new(in_initialize).walk(definition.body) if definition.name == "initialize"
        end
      end

      unconditional = initializer ? top_level_assignments(initializer.body) : Set(String).new

      # An assignment whose value reads the same variable is circular, even
      # when it is unconditional: `@value = options.fetch(:value, @value)` has
      # no type Crystal can start from. Those need the nil default too.
      circular = initializer ? circular_assignments(initializer.body) : Set(String).new
      nullable = assigned - (unconditional - circular)

      # Only variables assigned in initialize *and* not unconditionally: one
      # assigned purely from another method is already inferred from that
      # assignment, and giving it nil would make it Nil-only.
      needs_default = nullable & in_initialize - unconditional

      if (init = initializer) && !needs_default.empty?
        defaults = needs_default.to_a.map do |name|
          Crystal::Assign.new(
            Crystal::InstanceVar.new(name),
            Crystal::NilLiteral.new).as(Crystal::ASTNode)
        end
        init.body = Crystal::Expressions.new(defaults + [init.body])
      end

      node.body = Rewriter.new(nullable).transform(node.body)

      # The body is rewritten by a different transformer, which never re-enters
      # this one, so nested classes have to be dispatched explicitly. Without
      # this only the outermost class is ever analysed -- which is why a class
      # nested inside another looked like it had no instance variables at all.
      node.body = transform_nested(node.body)
      node
    end

    # Apply this pass to classes and modules declared inside a body.
    private def transform_nested(node : Crystal::ASTNode) : Crystal::ASTNode
      case node
      when Crystal::ClassDef
        transform(node.as(Crystal::ClassDef))
      when Crystal::ModuleDef
        node.as(Crystal::ModuleDef).body = transform_nested(node.as(Crystal::ModuleDef).body)
        node
      when Crystal::Expressions
        expressions = node.as(Crystal::Expressions)
        expressions.expressions = expressions.expressions.map { |e| transform_nested(e) }
        expressions
      else
        node
      end
    end

    # Ivars assigned by a direct statement of the method body, not nested in a
    # conditional or loop. Those are the ones Crystal can type without help.
    private def top_level_assignments(node : Crystal::ASTNode?) : Set(String)
      names = Set(String).new
      statements = node.is_a?(Crystal::Expressions) ? node.as(Crystal::Expressions).expressions : [node].compact

      statements.each do |statement|
        case statement
        when Crystal::Assign
          target = statement.as(Crystal::Assign).target
          names << target.as(Crystal::InstanceVar).name if target.is_a?(Crystal::InstanceVar)
        when Crystal::OpAssign
          target = statement.as(Crystal::OpAssign).target
          names << target.as(Crystal::InstanceVar).name if target.is_a?(Crystal::InstanceVar)
        when Crystal::MultiAssign
          statement.as(Crystal::MultiAssign).targets.each do |t|
            names << t.as(Crystal::InstanceVar).name if t.is_a?(Crystal::InstanceVar)
          end
        end
      end

      names
    end

    # Ivars assigned from a value that reads the same ivar.
    private def circular_assignments(node : Crystal::ASTNode?) : Set(String)
      names = Set(String).new
      statements = node.is_a?(Crystal::Expressions) ? node.as(Crystal::Expressions).expressions : [node].compact

      statements.each do |statement|
        next unless statement.is_a?(Crystal::Assign)
        assign = statement.as(Crystal::Assign)
        target = assign.target
        next unless target.is_a?(Crystal::InstanceVar)
        name = target.as(Crystal::InstanceVar).name
        names << name if reads_ivar?(assign.value, name)
      end

      names
    end

    private def reads_ivar?(node : Crystal::ASTNode?, name : String) : Bool
      return false unless node
      case node
      when Crystal::InstanceVar
        node.as(Crystal::InstanceVar).name == name
      when Crystal::Call
        call = node.as(Crystal::Call)
        reads_ivar?(call.obj, name) ||
          call.args.any? { |a| reads_ivar?(a, name) } ||
          reads_ivar?(call.block.try(&.body), name)
      when Crystal::Expressions
        node.as(Crystal::Expressions).expressions.any? { |e| reads_ivar?(e, name) }
      when Crystal::HashLiteral
        node.as(Crystal::HashLiteral).entries.any? { |e| reads_ivar?(e.key, name) || reads_ivar?(e.value, name) }
      when Crystal::ArrayLiteral
        node.as(Crystal::ArrayLiteral).elements.any? { |e| reads_ivar?(e, name) }
      when Crystal::StringInterpolation
        node.as(Crystal::StringInterpolation).expressions.any? { |e| reads_ivar?(e, name) }
      else
        false
      end
    end

    # Every instance variable assigned anywhere in a method.
    class Gather
      def initialize(@names : Set(String))
      end

      def walk(node : Crystal::ASTNode?) : Nil
        return unless node

        case node
        when Crystal::Assign
          record(node.as(Crystal::Assign).target)
          walk(node.as(Crystal::Assign).value)
        when Crystal::OpAssign
          record(node.as(Crystal::OpAssign).target)
          walk(node.as(Crystal::OpAssign).value)
        when Crystal::MultiAssign
          node.as(Crystal::MultiAssign).targets.each { |t| record(t) }
          node.as(Crystal::MultiAssign).values.each { |v| walk(v) }
        when Crystal::Call
          walk(node.as(Crystal::Call).obj)
          node.as(Crystal::Call).args.each { |a| walk(a) }
          walk(node.as(Crystal::Call).block.try(&.body))
        when Crystal::Expressions
          node.as(Crystal::Expressions).expressions.each { |e| walk(e) }
        when Crystal::If, Crystal::Unless
          walk(node.then); walk(node.else)
        when Crystal::While, Crystal::Until
          walk(node.body)
        when Crystal::Block
          walk(node.as(Crystal::Block).body)
        when Crystal::ProcLiteral
          walk(node.as(Crystal::ProcLiteral).def.body)
        when Crystal::VisibilityModifier
          walk(node.as(Crystal::VisibilityModifier).exp)
        when Crystal::Def, Crystal::ClassDef, Crystal::ModuleDef
          # Nested definitions have their own variables.
        end
      end

      private def record(target : Crystal::ASTNode) : Nil
        return unless target.is_a?(Crystal::InstanceVar)
        @names << target.as(Crystal::InstanceVar).name
      end
    end

    class Rewriter < Crystal::Transformer
      def initialize(@nullable : Set(String))
      end

      def transform(node : Crystal::Call) : Crystal::ASTNode
        # Recurse first. Wrapping before recursing re-enters this method on the
        # wrapper, whose receiver is still the instance variable.
        node.obj = node.obj.try(&.transform(self))
        node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))
        node.named_args = node.named_args.try(&.map { |na|
          Crystal::NamedArgument.new(na.name, na.value.transform(self)).as(Crystal::NamedArgument)
        })
        node.block = node.block.try(&.transform(self).as(Crystal::Block))

        if (obj = node.obj) && obj.is_a?(Crystal::InstanceVar) &&
           @nullable.includes?(obj.as(Crystal::InstanceVar).name)
          wrapper = Crystal::Call.new(obj.as(Crystal::InstanceVar), "not_nil!")
          loc = obj.location
          file = loc.try(&.filename).try(&.to_s) || ""
          note = Notes.record("NilStripped", file,
            loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
          Notes.tag(wrapper, note)
          node.obj = wrapper
        end

        node
      end

      def transform(node : Crystal::Def) : Crystal::ASTNode
        node.body = node.body.transform(self)
        node
      end

      def transform(node : Crystal::ClassDef) : Crystal::ASTNode
        # Nested classes have their own instance variables.
        node
      end
    end
  end
end
