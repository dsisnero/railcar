# Filter: lower Ruby's class-instance variables to Crystal class variables.
#
# Ruby lets a class or module keep state on the type object itself:
#
#   module Options
#     @options = {}
#
#     def self.define(name)
#       @options[name] = ...
#     end
#   end
#
# Crystal rejects that with "@instance_vars are not yet allowed in
# metaclasses: use @@class_vars instead". The state really does belong to the
# type, so the class variable is the direct spelling: `@@options`. References
# inside singleton methods (`def self.foo`) use the same storage in Ruby and
# map to the same `@@` variable in Crystal.
#
# Instance variables in ordinary instance methods are left alone: they are
# per-object in both languages and have nothing to do with class state. A
# class declaration is marked, because Ruby's class-instance variable is not
# inherited by subclasses while Crystal's class variable is shared with them;
# modules cannot be subclassed so the mapping is exact there.

require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class ClassIvars < Crystal::Transformer
    def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
      node.body = rewrite_type_body(node.body)
      node.body = node.body.transform(self)
      node
    end

    def transform(node : Crystal::ClassDef) : Crystal::ASTNode
      has_class_state = contains_ivars?(node.body)
      node.body = rewrite_type_body(node.body)
      node.body = node.body.transform(self)
      mark(node) if has_class_state
      node
    end

    private def rewrite_type_body(body : Crystal::ASTNode?) : Crystal::ASTNode?
      body.try(&.transform(ClassScope.new))
    end

    private def contains_ivars?(node : Crystal::ASTNode?) : Bool
      return false unless node

      finder = Finder.new
      node.accept(finder)
      finder.found?
    end

    private def mark(node : Crystal::ClassDef) : Nil
      loc = node.location
      file = loc.try(&.filename).try(&.to_s) || ""
      note = Notes.record("ClassIvar", file,
        loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
      Notes.tag(node, note)
    end

    # Rewrites @x to @@x in a type's own body: top-level expressions and
    # singleton methods see the class object's state. Instance methods keep
    # their own @x, and nested types are handled when the outer transformer
    # reaches them.
    private class ClassScope < Crystal::Transformer
      def transform(node : Crystal::InstanceVar) : Crystal::ASTNode
        Crystal::ClassVar.new("@@#{node.name.lchop('@')}").at(node.location)
      end

      # Forwardable's `delegate ..., to: @x` macro runs in the class body but
      # expands to instance methods that read the instance variable, so its
      # target is not class state.
      def transform(node : Crystal::Call) : Crystal::ASTNode
        return node if node.name == "delegate"
        node.obj = node.obj.try(&.transform(self))
        node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))
        node.named_args = node.named_args.try(&.map { |na|
          Crystal::NamedArgument.new(na.name, na.value.transform(self)).as(Crystal::NamedArgument)
        })
        node.block = node.block.try(&.transform(self).as(Crystal::Block))
        node
      end

      def transform(node : Crystal::Def) : Crystal::ASTNode
        # Only singleton methods act on the class object. An instance method's
        # @x is per-object and must stay an instance variable.
        return node unless node.receiver

        node.args.map! { |arg| arg.transform(self).as(Crystal::Arg) }
        node.body = node.body.transform(self)
        node.receiver = node.receiver.try(&.transform(self))
        node.double_splat = node.double_splat.try(&.transform(self))
        node.block_arg = node.block_arg.try(&.transform(self))
        node
      end

      # Nested types need their own scope; the outer pass transforms them.
      def transform(node : Crystal::ClassDef) : Crystal::ASTNode
        node
      end

      def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
        node
      end

      # `@root : Railcar::Any` at the top of a class body declares an instance
      # variable's type; it is not class state and must stay an instance
      # variable. Rewriting it to @@root created a class variable annotation
      # while the initializer kept assigning @root.
      def transform(node : Crystal::TypeDeclaration) : Crystal::ASTNode
        node.declared_type = node.declared_type.transform(self)
        node.value = node.value.try(&.transform(self))
        node
      end
    end

    # Finds instance variables in the class-side scope only (so a class that
    # merely has instance methods is not marked).
    private class Finder < Crystal::Visitor
      getter? found = false

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::InstanceVar)
        @found = true
        false
      end

      def visit(node : Crystal::Def)
        node.receiver ? true : false
      end

      def visit(node : Crystal::TypeDeclaration)
        false
      end

      def visit(node : Crystal::ClassDef)
        false
      end

      def visit(node : Crystal::ModuleDef)
        false
      end
    end
  end
end
