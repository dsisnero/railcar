# Filter: drop top-level include/extend.
#
# Ruby lets a file mix a module into `main` by writing `include Foo` at the top
# level -- terminal-table's import.rb does exactly that to expose its helpers.
# Crystal has no top-level `include`; it is only valid inside a class or module.
#
# Nothing can replace it, so the statement is dropped and marked. It is a
# legitimate no-op for a port: the methods it mixed into `main` have no caller
# that survives transpilation anyway.

require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class TopLevelIncludes < Crystal::Transformer
    # Only the root statement list is inspected. Anything inside a class or
    # module body is a normal include and must be left alone.
    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      node.expressions = node.expressions.map do |statement|
        case statement
        when Crystal::Include, Crystal::Extend
          loc = statement.location
          file = loc.try(&.filename).try(&.to_s) || ""
          Notes.record("TopLevelInclude", file,
            loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
          Crystal::Nop.new.as(Crystal::ASTNode)
        else
          statement
        end
      end
      node
    end
  end
end
