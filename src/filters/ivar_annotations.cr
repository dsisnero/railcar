# Filter: declare instance variable types supplied from outside.
#
# Crystal refuses to infer an instance variable whose type it cannot prove:
#
#   can't infer the type of instance variable '@value' of Terminal::Table::Cell
#   instance variable '@data' ... was inferred to be Nil
#
# The project's own inference passes resolve most of these from usage and from
# runtime observations. What remains are shapes no amount of looking will settle
# -- a variable assigned through a chain the analysis does not follow.
#
# This filter applies a type map produced by tools/annotate.rb, which drives a
# loop over the compiler's errors: emit, compile, read what Crystal says it
# cannot infer, declare that one variable, repeat. Every declaration it applies
# is marked with the compiler's own reason, so the generated code says why the
# annotation exists rather than looking like an arbitrary assertion.
#
# Input format: {"Class::Name": {"@ivar": "Type expression"}}

require "json"
require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class IvarAnnotations < Crystal::Transformer
    def self.load(path : String) : Hash(String, Hash(String, String))
      raw = JSON.parse(File.read(path))
      result = {} of String => Hash(String, String)
      raw.as_h.each do |class_name, vars|
        entries = {} of String => String
        vars.as_h.each do |name, type|
          # JSON::Any#as_s works on JSON values; a plain String from as_h needs
          # to_s instead.
          entries[name.to_s] = type.to_s
        end
        result[class_name] = entries
      end
      result
    end

    def initialize(@annotations : Hash(String, Hash(String, String)))
      @scope = [] of String
    end

    def transform(node : Crystal::ClassDef) : Crystal::ASTNode
      push_scope(node.name)
      apply(node)
      node.body = node.body.transform(self)
      @scope.pop(node.name.names.size)
      node
    end

    def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
      push_scope(node.name)
      node.body = node.body.transform(self)
      @scope.pop(node.name.names.size)
      node
    end

    # `module Kramdown::Converter::SyntaxHighlighter` opens three nested
    # modules, not one named by its last segment. The annotation keys use the
    # compiler's fully-qualified class names, so every segment must be on the
    # scope stack. A leading :: path is absolute.
    private def push_scope(path : Crystal::Path) : Nil
      @scope.clear if path.global?
      path.names.each { |name| @scope << name }
    end

    private def apply(node : Crystal::ClassDef) : Nil
      vars = @annotations[@scope.join("::")]?
      return unless vars

      # A class whose body is a single definition has that Def directly as its
      # body, not wrapped in Expressions; wrap it so declarations can be
      # prepended.
      body = if existing = node.body.as?(Crystal::Expressions)
               existing
             else
               wrapped = Crystal::Expressions.new([node.body].compact)
               node.body = wrapped
               wrapped
             end

      declarations = [] of Crystal::ASTNode
      vars.each do |name, type|
        declared_type = Crystal::Parser.parse(type).as(Crystal::ASTNode)
        declaration = if name.starts_with?("@@")
                        # A class variable whose type is not nilable needs an
                        # initializer; uninitialized keeps the assertion while
                        # the class body's real assignment runs at load time.
                        Crystal::UninitializedVar.new(
                          Crystal::ClassVar.new(name),
                          declared_type).as(Crystal::ASTNode)
                      else
                        ivar = name.starts_with?("@") ? name : "@#{name}"
                        Crystal::TypeDeclaration.new(
                          Crystal::InstanceVar.new(ivar),
                          declared_type).as(Crystal::ASTNode)
                      end

        loc = node.location
        file = loc.try(&.filename).try(&.to_s) || ""
        note = Notes.record("IvarAnnotated", file,
          loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
        Notes.tag(declaration, note)

        declarations << declaration
      end

      body.expressions = declarations + body.expressions
    end
  end
end
