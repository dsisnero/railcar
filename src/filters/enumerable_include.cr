# Filter: give a bare `include Enumerable` an element type.
#
# Ruby's Enumerable is not parameterized: a class includes it and defines
# `each`, and callers discover the element type from the yielded values.
# Crystal's Enumerable(T) requires a concrete T at the include site:
#
#   class Profiler
#     include Enumerable
#
#   # Crystal: generic type arguments must be specified when including Enumerable(T)
#
# Naming the element type statically would need a whole-class analysis of
# `each`, including calls that forward a block. Until a pass can prove T, use
# Railcar::Any (the closed union of observed classes) and mark the include so
# the erased element type is visible in the generated source.
#
# The include is emitted as a reopening of the class at the end of the file.
# Crystal resolves an alias used in an `include` immediately, while
# Railcar::Any names classes defined later in the file; by the end of the file
# every class exists, so the alias resolves while the class body still gets the
# Enumerable methods.

require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class EnumerableInclude
    record Deferred, path : Array(String), location : Crystal::Location?,
      module_def : Bool, note : Notes::Note

    @namespace = [] of String
    @deferred = [] of Deferred

    def process(node : Crystal::ASTNode) : Crystal::ASTNode
      @namespace = [] of String
      @deferred = [] of Deferred
      transformed = node.transform(Transformer.new(self))

      return transformed if @deferred.empty?

      unless transformed.is_a?(Crystal::Expressions)
        transformed = Crystal::Expressions.new([transformed])
      end
      expressions = transformed.as(Crystal::Expressions)
      @deferred.each do |entry|
        include_node = Crystal::Include.new(generic_any)
        include_node.location = entry.location
        Notes.tag(include_node, entry.note)
        body = Crystal::Expressions.new([include_node.as(Crystal::ASTNode)])
        path = Crystal::Path.new(entry.path)
        reopening = if entry.module_def
                      Crystal::ModuleDef.new(path, body: body)
                    else
                      Crystal::ClassDef.new(path, body: body)
                    end
        reopening.location = entry.location
        expressions.expressions << reopening.as(Crystal::ASTNode)
      end
      transformed
    end

    def generic_any : Crystal::Generic
      Crystal::Generic.new(
        Crystal::Path.new("Enumerable"),
        [Crystal::Path.new(["Railcar", "Any"]).as(Crystal::ASTNode)] of Crystal::ASTNode)
    end

    def record_include(node : Crystal::Include, path : Array(String), module_def : Bool) : Nil
      loc = node.location
      file = loc.try(&.filename).try(&.to_s) || ""
      note = Notes.record("EnumerableInclude", file,
        loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
      @deferred << Deferred.new(path.dup, loc, module_def, note)
    end

    class Transformer < Crystal::Transformer
      def initialize(@filter : EnumerableInclude)
      end

      def transform(node : Crystal::Expressions) : Crystal::ASTNode
        node.expressions = node.expressions.map { |e| e.transform(self).as(Crystal::ASTNode) }
        node
      end

      def transform(node : Crystal::ClassDef) : Crystal::ASTNode
        path = @filter.@namespace + node.name.names
        node.body = process_body(node.body, path, false)
        @filter.@namespace.concat(node.name.names)
        begin
          node.body = node.body.transform(self)
        ensure
          @filter.@namespace.pop(node.name.names.size)
        end
        node
      end

      def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
        path = @filter.@namespace + node.name.names
        node.body = process_body(node.body, path, true)
        @filter.@namespace.concat(node.name.names)
        begin
          node.body = node.body.transform(self)
        ensure
          @filter.@namespace.pop(node.name.names.size)
        end
        node
      end

      private def process_body(body : Crystal::ASTNode, path : Array(String),
                               module_def : Bool) : Crystal::ASTNode
        if body.is_a?(Crystal::Expressions)
          expressions = body.as(Crystal::Expressions)
          expressions.expressions = expressions.expressions.map do |statement|
            rewrite(statement, path, module_def)
          end
          body
        else
          rewrite(body, path, module_def)
        end
      end

      private def rewrite(statement : Crystal::ASTNode, path : Array(String),
                          module_def : Bool) : Crystal::ASTNode
        if statement.is_a?(Crystal::Include)
          name = statement.as(Crystal::Include).name
          if name.is_a?(Crystal::Path) && name.names == ["Enumerable"]
            @filter.record_include(statement.as(Crystal::Include), path, module_def)
            return Crystal::Nop.new.as(Crystal::ASTNode)
          end
        end
        statement
      end
    end
  end
end
