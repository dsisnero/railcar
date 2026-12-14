# Filter: lower Ruby's require/load-error guards to Crystal's static linking.
#
# Ruby threads loaded libraries lazily and guards the attempt:
#
#   begin
#     require 'optional'
#     AVAILABLE = true
#     class Extension < ::Optional::Base
#     end
#   rescue LoadError, SyntaxError
#     AVAILABLE = false
#   end
#
# Crystal resolves `require` at compile time. A missing library is a compile
# error, not a runtime exception the program can catch, and a type cannot be
# declared dynamically inside begin/rescue. The guarded body is therefore
# emitted unconditionally and the rescue branch is dropped, which matches Ruby
# whenever the library is present -- the case Crystal is being asked to build.
# The rewrite is marked, because the branch is a semantic decision.
#
# The same applies to a dynamic require call:
#
#   require("kramdown/#{type}/#{name}")
#
# There is no runtime require in Crystal; the code has to be linked in
# statically, so the call is treated as satisfied (`true`). If the dynamic
# require actually loaded something, that file must be required statically.

require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class RequireGuard < Crystal::Transformer
    # Exceptions a Ruby require instruction is known to raise. Only guards
    # limited to these are unwrapped: a bare rescue or a guard for another
    # exception may be handling real runtime failures in the body.
    REQUIRE_ERRORS = %w[LoadError SyntaxError]

    def transform(node : Crystal::ExceptionHandler) : Crystal::ASTNode
      return node unless require_guard?(node)

      body = node.body.transform(self)
      note = Notes.record("RequireGuard",
        node.location.try(&.filename).try(&.to_s) || "",
        node.location.try(&.line_number) || 0,
        node.location.try(&.column_number) || 0)
      Notes.tag(body, note)
      body
    end

    def transform(node : Crystal::Call) : Crystal::ASTNode
      if node.obj.nil? && node.block.nil? && node.name == "autoload"
        # Ruby registers a file to load when a constant is first referenced.
        # Crystal has no lazy loading, so the registration is a no-op here:
        # the constant must be defined or required statically instead.
        loc = node.location
        note = Notes.record("Autoload",
          loc.try(&.filename).try(&.to_s) || "",
          loc.try(&.line_number) || 0,
          loc.try(&.column_number) || 0)
        nop = Crystal::Nop.new.as(Crystal::ASTNode)
        Notes.tag(nop, note)
        return nop
      end

      if node.obj.nil? && node.block.nil? &&
         node.name.in?("require", "require_relative")
        # A literal require was already translated to Crystal::Require; only
        # the dynamic form reaches here.
        if node.args.size == 1 && (str = node.args[0]).is_a?(Crystal::StringLiteral)
          return Crystal::Require.new(str.value).at(node.location)
        end
        note = Notes.record("DynamicRequire",
          node.location.try(&.filename).try(&.to_s) || "",
          node.location.try(&.line_number) || 0,
          node.location.try(&.column_number) || 0)
        replacement = Crystal::BoolLiteral.new(true).at(node.location)
        Notes.tag(replacement, note)
        return replacement
      end

      node.obj = node.obj.try(&.transform(self))
      node.args = node.args.map { |a| a.transform(self).as(Crystal::ASTNode) }
      node.block = node.block.try(&.transform(self).as(Crystal::Block))
      node
    end

    private def require_guard?(handler : Crystal::ExceptionHandler) : Bool
      rescues = handler.rescues
      return false unless rescues
      return false if rescues.empty?

      all_require_errors = rescues.all? do |rescue_node|
        types = rescue_node.types
        !types.nil? && !types.empty? && types.all? do |type|
          type.is_a?(Crystal::Path) &&
            REQUIRE_ERRORS.includes?(type.as(Crystal::Path).names.last)
        end
      end
      return false unless all_require_errors

      contains_require?(handler.body)
    end

    private def contains_require?(node : Crystal::ASTNode?) : Bool
      return false unless node

      finder = RequireFinder.new
      node.accept(finder)
      finder.found?
    end

    private class RequireFinder < Crystal::Visitor
      getter? found = false

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Require)
        @found = true
        false
      end

      def visit(node : Crystal::Call)
        if node.obj.nil? && node.name.in?("require", "require_relative")
          @found = true
        end
        true
      end
    end
  end
end
