# Filter: pass Ruby keyword arguments the way Ruby does.
#
# In Ruby, `Table.new(headings: [...], rows: [...])` passes a single positional
# Hash, unless the callee declares keyword parameters. Crystal instead requires
# named arguments to match declared parameters, so the call does not compile
# against a method that takes `options`.
#
# Deciding which is which needs the callee's signature, and a call site does not
# know it. Rather than a whole-program symbol table, this uses a local and
# deliberately conservative rule:
#
#   - a call whose name is defined *in this program* with keyword parameters
#     keeps Crystal named arguments
#   - `new` keeps them only when some `initialize` here declares keywords
#   - everything else gets the keywords folded into a Hash literal, which is
#     what Ruby would have done
#
# The rule is per-file, so a call to a keyword-taking method in another file
# will be folded incorrectly. That is a known limitation, and it fails loudly
# (wrong arity) rather than silently.

require "compiler/crystal/syntax"

module Railcar
  class KeywordArguments < Crystal::Transformer
    @keyword_defs : Set(String)
    @initialize_keywords : Bool
    @scanned = false

    # `known_methods` / `known_initialize` carry definitions from sibling files
    # in project mode. A call in table.rb to `Separator.new(border_type: ...)`
    # cannot see separator.rb's keyword signature from a single-file scan, so
    # project mode seeds the scan with every file's definitions.
    def initialize(known_methods : Set(String) = Set(String).new,
                   known_initialize : Bool = false)
      @keyword_defs = Set(String).new
      @keyword_defs.concat(known_methods)
      @initialize_keywords = known_initialize
    end

    # Collect method names with keyword parameters from an already translated
    # AST, for project-mode seeding.
    def self.collect_keywords(ast : Crystal::ASTNode) : {Set(String), Bool}
      pass = new
      pass.absorb(ast)
      {pass.keyword_defs, pass.initialize_keywords?}
    end

    protected def absorb(ast : Crystal::ASTNode) : Nil
      scan(ast)
    end

    protected getter keyword_defs
    protected getter? initialize_keywords

    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      # Scan the whole program once. Resetting per Expressions threw away every
      # keyword definition as soon as a multi-statement method body was walked,
      # so calls after any such def had their keywords folded into a Hash.
      unless @scanned
        @scanned = true
        scan(node)
      end
      # Recurse through the base implementation, which is what walks children
      # for every node type.
      node.expressions = node.expressions.map { |e| e.transform(self).as(Crystal::ASTNode) }
      node
    end

    def transform(node : Crystal::Call) : Crystal::ASTNode
      node.obj = node.obj.try(&.transform(self))
      node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))
      node.block = node.block.try(&.transform(self).as(Crystal::Block))

      named = node.named_args
      return node if named.nil? || named.empty?
      return node if accepts_named?(node.name)

      # Fold into a Hash literal, which is what Ruby would have passed.
      entries = named.not_nil!.map do |argument|
        Crystal::HashLiteral::Entry.new(
          Crystal::SymbolLiteral.new(argument.name),
          argument.value)
      end
      node.named_args = nil
      node.args = node.args + [Crystal::HashLiteral.new(entries).as(Crystal::ASTNode)]
      node
    end

    private def accepts_named?(name : String) : Bool
      return true if name == "initialize"
      return @initialize_keywords if name == "new"
      @keyword_defs.includes?(name)
    end

    # A definition accepts keyword parameters when it has a splat separator with
    # parameters after it (Crystal makes those named), or when it declares a
    # double splat. The separator is emitted with an empty name; a real Ruby
    # `*rest` carries a name, and in Crystal the parameters after it are named
    # just the same, so the name is not part of the test.
    private def scan(node : Crystal::ASTNode?) : Nil
      return unless node

      case node
      when Crystal::Def
        if (index = node.splat_index) && (index + 1) < node.args.size
          @keyword_defs << node.name
          @initialize_keywords = true if node.name == "initialize"
        end
        @keyword_defs << node.name if node.double_splat
        @initialize_keywords = true if node.name == "initialize" && node.double_splat
        scan(node.body)
      when Crystal::Expressions
        node.expressions.each { |e| scan(e) }
      when Crystal::ClassDef, Crystal::ModuleDef
        scan(node.body)
      when Crystal::VisibilityModifier
        scan(node.exp)
      when Crystal::Call
        scan(node.block.try(&.body))
      when Crystal::If, Crystal::Unless
        scan(node.then)
        scan(node.else)
      when Crystal::Case
        node.whens.each { |when_node| scan(when_node.body) }
        scan(node.else)
      when Crystal::ExceptionHandler
        scan(node.body)
        node.rescues.try &.each { |rescue_node| scan(rescue_node.body) }
        scan(node.else)
        scan(node.ensure)
      when Crystal::Block
        scan(node.body)
      end
    end
  end
end
