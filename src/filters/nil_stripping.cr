# Filter: strip nil from instance variables read as receivers.
#
# Ruby instance variables exist from first assignment and are nil before it.
# Crystal requires an instance variable to be assigned in `initialize`, and if
# it is only assigned elsewhere it becomes nilable:
#
#   class Border
#     def [](key)
#       @data[key]        # @data is Hash | Nil here
#     end
#
#     def data=(value)
#       @data = value     # only assignment; initialize never touches it
#     end
#   end
#
# Ruby fails the same way at runtime (NoMethodError on nil), so the nil half of
# the union is unreachable in any program that works. Inserting `not_nil!` where
# the variable is used as a *receiver* preserves the meaning and lets the code
# compile:
#
#   @data.not_nil![key]
#
# Deliberately narrow: only reads used as a receiver are rewritten. Assignments
# keep their target, and a bare `if @data` stays a truthiness test rather than
# becoming always-true.

require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class NilStripping < Crystal::Transformer
    def transform(node : Crystal::ClassDef) : Crystal::ASTNode
      initialized = Set(String).new
      assigned = Set(String).new
      Gather.new(initialized, assigned).walk(node.body, "initialize")

      nullable = assigned - initialized
      node.body = Rewriter.new(nullable).transform(node.body)
      node
    end

    # Which instance variables are assigned in initialize, and which anywhere.
    class Gather
      def initialize(@initialized : Set(String), @assigned : Set(String))
      end

      def walk(node : Crystal::ASTNode?, method : String) : Nil
        return unless node

        case node
        when Crystal::Def
          walk(node.body, node.name)
        when Crystal::Assign
          record(node.target, method)
          walk(node.value, method)
        when Crystal::OpAssign
          record(node.target, method)
          walk(node.value, method)
        when Crystal::MultiAssign
          node.targets.each { |t| record(t, method) }
          node.values.each { |v| walk(v, method) }
        when Crystal::Call
          # `@x ||= v` on an index target arrives as a call target; `@x` as an
          # argument is a read and is not recorded here.
          walk(node.obj, method)
          node.args.each { |a| walk(a, method) }
          walk(node.block.try(&.body), method)
        when Crystal::Expressions
          node.expressions.each { |e| walk(e, method) }
        when Crystal::If, Crystal::Unless
          walk(node.then, method); walk(node.else, method)
        when Crystal::While, Crystal::Until
          walk(node.body, method)
        when Crystal::Block
          walk(node.body, method)
        when Crystal::ClassDef, Crystal::ModuleDef
          # Nested types have their own instance variables.
        end
      end

      private def record(target : Crystal::ASTNode, method : String) : Nil
        return unless target.is_a?(Crystal::InstanceVar)
        name = target.as(Crystal::InstanceVar).name
        @assigned << name
        @initialized << name if method == "initialize"
      end
    end

    # Wraps reads of a nilable instance variable when it is used as a receiver.
    class Rewriter < Crystal::Transformer
      def initialize(@nullable : Set(String))
      end

      def transform(node : Crystal::Call) : Crystal::ASTNode
        # Recurse first, then wrap. Wrapping before recursing re-enters this
        # method on the wrapper whose receiver is still the instance variable,
        # and recurses forever.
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
