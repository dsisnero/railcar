# Filter: index reads return nil, the way Ruby does.
#
# Ruby's `a[i]` and `h[k]` return nil when the index is out of bounds or the key
# is missing. Crystal's `[]` raises instead -- IndexError and KeyError -- and
# offers `[]?` for the nil-returning form.
#
#   h[:missing]   # Ruby: nil      Crystal []  : KeyError
#                 #               Crystal []? : nil
#
# So every index *read* maps to `[]?`. Write targets are untouched: `h[k] = v`
# is `[]=`, not a read.
#
# Constant receivers are excluded: `Dir["*.rb"]` and `Array[...]` are class
# methods spelled with brackets, not index reads, and have no `[]?`.
#
# The consequence to keep in mind: results become nilable. That is faithful, and
# a value used in arithmetic then needs `not_nil!` -- Ruby's semantics showing
# through, not a defect of the translation.

require "compiler/crystal/syntax"

module Railcar
  class IndexAccess < Crystal::Transformer
    @proc_vars = Set(String).new
    @scanned = false

    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      unless @scanned
        @scanned = true
        finder = ProcVarFinder.new
        node.accept(finder)
        @proc_vars = finder.proc_vars
      end
      node.expressions = node.expressions.map { |e| e.transform(self).as(Crystal::ASTNode) }
      node
    end

    # An assignment target is not a read. `h[k] ||= v` must keep `[]`, or the
    # result is `h[k]? ||= v`, which does not parse.
    def transform(node : Crystal::OpAssign) : Crystal::ASTNode
      node.value = node.value.transform(self)
      node
    end

    def transform(node : Crystal::Call) : Crystal::ASTNode
      node.obj = node.obj.try(&.transform(self))
      node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))
      node.named_args = node.named_args.try(&.map { |na|
        Crystal::NamedArgument.new(na.name, na.value.transform(self)).as(Crystal::NamedArgument)
      })
      node.block = node.block.try(&.transform(self).as(Crystal::Block))

      if obj = node.obj
        # Destructuring temporaries are tuples whose elements always exist, so
        # indexing them is not the nil-returning case: `__pair1[0]?` would make
        # every destructured value nilable.
        destructured = obj.is_a?(Crystal::Var) &&
                       obj.as(Crystal::Var).name.starts_with?("__pair")
        proc_receiver = obj.is_a?(Crystal::Var) &&
                        @proc_vars.includes?(obj.as(Crystal::Var).name)
        unless obj.is_a?(Crystal::Path) || obj.is_a?(Crystal::Global) ||
               destructured || proc_receiver
          node.name = "[]?" if node.name == "[]" && node.args.size == 1
        end
      end

      node
    end

    # Finds variables that only ever hold a ProcLiteral (`double = ->(x){...}`).
    # Proc#[] is a call, not a nil-returning lookup, so those receivers keep
    # `[]` instead of becoming `[]?`.
    private class ProcVarFinder < Crystal::Visitor
      @proc_counts = Hash(String, Int32).new(0)
      @other_counts = Hash(String, Int32).new(0)

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Assign)
        if (target = node.target).is_a?(Crystal::Var)
          name = target.as(Crystal::Var).name
          if node.value.is_a?(Crystal::ProcLiteral)
            @proc_counts[name] += 1
          else
            @other_counts[name] += 1
          end
        end
        true
      end

      def proc_vars : Set(String)
        @proc_counts.keys.select { |name| @other_counts[name] == 0 }.to_set
      end
    end
  end
end
