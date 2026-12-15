require "spec"
require "../src/generator/prism_translator"

def translate(ruby : String) : String
  Railcar::PrismTranslator.translate(ruby).to_s
end

describe Railcar::PrismTranslator do
  describe "literals" do
    it "translates strings" do
      translate(%("hello")).should eq %("hello")
    end

    it "translates symbols" do
      translate(":foo").should eq ":foo"
    end

    it "translates integers" do
      translate("42").should eq "42"
    end

    it "translates booleans" do
      translate("true").should eq "true"
      translate("false").should eq "false"
    end

    it "translates nil" do
      translate("nil").should eq "nil"
    end

    it "translates arrays" do
      translate("[1, 2, 3]").should eq "[1, 2, 3]"
    end

    it "translates hashes" do
      result = translate("{a: 1, b: 2}")
      # Ruby {a: 1} → symbol keys: {:a => 1} or {a: 1}
      (result.includes?(":a") && result.includes?(":b")).should be_true
    end
  end

  describe "ranges" do
    it "maps zero-argument Range#first and #last to begin and end" do
      translate("(1..5).first").should eq "(1..5).begin"
      translate("(1..5).last").should eq "(1..5).end"
    end

    it "keeps arguments on Range#first" do
      result = translate("(1..Float::INFINITY).first(3)")
      result.should contain ".first(3)"
      result.should_not contain ".begin"
    end
  end

  describe "variables" do
    it "translates local variables" do
      translate("x = 1").should eq "x = 1"
    end

    it "translates instance variables" do
      translate("@foo").should eq "@foo"
    end

    it "translates instance variable assignment" do
      translate("@foo = 1").should eq "@foo = 1"
    end

    it "translates operator assignment" do
      translate("x += 1").should eq "x += 1"
    end
  end

  describe "method calls" do
    it "translates simple method call" do
      translate("foo").should eq "foo"
    end

    it "translates method with arguments" do
      translate("foo(1, 2)").should eq "foo(1, 2)"
    end

    it "translates method on receiver" do
      translate("obj.method").should eq "obj.method"
    end

    it "translates chained calls" do
      translate("a.b.c").should eq "a.b.c"
    end

    it "translates keyword arguments" do
      result = translate("foo(bar: 1, baz: 2)")
      result.should contain "foo"
      result.should contain "bar:"
      result.should contain "baz:"
    end

    it "translates method with block" do
      result = translate("items.each do |item|\n  puts item\nend")
      result.should contain "items.each"
      result.should contain "item"
    end

    # A bare `macro(...)` is the macro keyword to Crystal's parser; without the
    # receiver the emitted method cannot even parse.
    it "gives a receiver to a call named after a Crystal keyword" do
      translate("macro(\"P\")").should eq %(self.macro("P"))
    end

    it "leaves an explicit receiver on a keyword-named call alone" do
      translate("obj.macro(1)").should eq "obj.macro(1)"
    end
  end

  describe "blocks and block arguments" do
    it "destructures a block over an array-of-arrays literal" do
      result = translate("[[1, 2], [3, 4]].map { |a, b| a + b }")
      result.should match(/map do \|__pair\d+\|/)
      result.should contain "a = __pair"
      result.should contain "b = __pair"
    end

    it "turns block.nil? into !block_given?" do
      result = translate("def guard(&blk)\n  blk.nil?\nend")
      result.should contain "!block_given?"
      result.should_not contain "block_given?.nil?"
    end
  end

  describe "keyword rest parameters" do
    it "turns Crystal's NamedTuple into a Hash at the top of the body" do
      result = translate("def options(**opts)\n  opts.sort\nend")
      result.should contain "def options(**opts)"
      result.should contain "opts = opts.to_h"
    end
  end

  describe "multiple assignment" do
    it "destructures a nested group through a temporary" do
      result = translate("(c, d), e = [1, 2], 3")
      result.should contain "c, d ="
      result.should contain "e"
      result.should_not contain "__railcar_destructure1, e = c"
    end
  end

  describe "splat and post parameters" do
    it "turns the rest parameter into an Array in the body" do
      result = translate("def f(*args)\n  args.inspect\nend")
      result.should contain "def f(*__railcar_rest__)"
      result.should contain "args = __railcar_rest__.to_a"
    end

    it "peels trailing positional parameters off the rest tuple" do
      result = translate("def f(a, *rest, z)\n  z\nend")
      result.should contain "def f(a, *__railcar_rest__)"
      result.should contain "rest = __railcar_rest__.to_a"
      result.should contain "z = rest.pop"
      result.should_not contain ", z)"
    end
  end

  describe "global variables" do
    it "maps $stdout to Crystal's STDOUT constant" do
      translate("$stdout.puts 1").should eq "STDOUT.puts(1)"
    end

    it "maps $stderr and $stdin" do
      translate("$stderr.puts $stdin").should contain "STDERR.puts"
      translate("$stderr.puts $stdin").should contain "STDIN"
    end
  end

  describe "runtime symbols" do
    it "folds to_sym on a string literal to a symbol" do
      translate(%("rouge".to_sym)).should eq ":rouge"
    end

    it "folds intern on a string literal to a symbol" do
      translate(%("rouge".intern)).should eq ":rouge"
    end

    # Crystal has no runtime String#to_sym; route through the finite-symbol
    # lookup helper, which raises for values outside the program's literals.
    it "routes a runtime intern through the finite-symbol helper" do
      translate("klass_name.downcase.intern").should eq "Railcar.__to_sym(klass_name.downcase)"
    end
  end

  describe "interpolated symbols" do
    it "folds an interpolated symbol whose parts are constants" do
      translate(%(:"dynamic\#{1 + 1}")).should contain ":dynamic2"
    end

    it "routes a runtime interpolated symbol through the finite-symbol helper" do
      result = translate(%(:"dynamic\#{value}"))
      result.should contain "Railcar.__to_sym"
      result.should contain "dynamic"
    end
  end

  describe "rescue modifier" do
    it "translates a trailing rescue into a begin/rescue expression" do
      result = translate("value = parse(text) rescue nil")
      result.should contain "rescue"
      result.should contain "parse(text)"
      result.should contain "nil"
    end

    it "keeps the rescue value as the value of the expression" do
      translate("(1 / 0 rescue 42)").should contain "rescue"
    end
  end

  describe "constants" do
    it "translates constant read" do
      translate("Foo").should eq "Foo"
    end

    it "translates constant path" do
      translate("Foo::Bar").should eq "Foo::Bar"
    end

    # A leading :: forces top-level lookup in Ruby. Crystal's :: does the same,
    # so dropping it would change which constant a nested name resolves to:
    # `include ::Kramdown` inside Kramdown::Parser must not mean the parser.
    it "preserves a top-level constant path" do
      translate("include ::Kramdown").should contain "include ::Kramdown"
    end

    it "preserves a top-level prefix on a longer path" do
      translate("::Foo::Bar.baz").should eq "::Foo::Bar.baz"
    end

    it "lowers inline private def into a visibility modifier" do
      result = translate("class Box\n  private def secret\n    1\n  end\nend")
      result.should contain "private def secret"
      result.should_not contain "private ("
    end

    it "maps a reopened core struct to Crystal's name and kind" do
      result = translate("class Symbol\n  def to_liquid\n    to_s\n  end\nend")
      result.should contain "struct Symbol"
      result.should_not contain "class Symbol"
    end

    it "maps Numeric and TrueClass reopens to Crystal core types" do
      translate("class Numeric\nend").should contain "struct Number"
      translate("class TrueClass\nend").should contain "struct Bool"
    end

    it "keeps Ruby ternary as a Crystal ternary expression" do
      result = translate("def pick(x)\n  return x.empty? ? [] : [x]\nend")
      result.should contain "x.empty? ?"
      result.should_not contain "return if"
    end

    it "turns a dynamic respond_to? into a marked capability probe" do
      Railcar::Notes.reset
      result = translate("def supported?(value, name)\n  value.respond_to?(name)\nend")
      result.should contain "true"
      result.should_not contain "responds_to?(name)"
      Railcar::Notes.all.map(&.node_type).should contain "CapabilityProbe"
    end

    it "turns respond_to? with a string literal into a symbol" do
      translate("value.respond_to?(\"size\")").should contain "responds_to?(:size)"
    end

    it "marks include with a non-constant module instead of emitting Anonymous" do
      Railcar::Notes.reset
      result = translate("def add_filter(filter)\n  include(filter)\nend")
      result.should_not contain "Anonymous"
      result.should contain "include(filter)"
      Railcar::Notes.all.map(&.node_type).should contain "RuntimeMetaprogramming"
    end
  end

  describe "class definitions" do
    it "translates simple class" do
      result = translate("class Foo\nend")
      result.should contain "class Foo"
      result.should contain "end"
    end

    it "translates class with superclass" do
      result = translate("class Foo < Bar\nend")
      result.should contain "class Foo < Bar"
    end

    it "translates class with body" do
      result = translate("class Foo\n  def bar\n    1\n  end\nend")
      result.should contain "class Foo"
      result.should contain "def bar"
    end
  end

  describe "method definitions" do
    it "translates simple method" do
      result = translate("def foo\n  1\nend")
      result.should contain "def foo"
      result.should contain "1"
    end

    it "translates method with parameters" do
      result = translate("def foo(x, y)\n  x + y\nend")
      result.should contain "def foo(x, y)"
    end

    it "translates empty method" do
      result = translate("def foo\nend")
      result.should contain "def foo"
    end

    # Ruby's anonymous splat accepts any positional arguments; Crystal's bare
    # `*` is the keyword separator and accepts none, so it needs a name.
    it "names an anonymous rest parameter" do
      result = translate("def foo(*)\n  1\nend")
      result.should contain "def foo(*__railcar_rest__)"
      result.should contain "_rest = __railcar_rest__.to_a"
    end

    it "names an anonymous keyword rest parameter" do
      translate("def foo(**)\n  1\nend").should contain "def foo(**_keywords)"
    end

    it "keeps a bare splat as the keyword separator" do
      translate("def foo(x: 1)\n  x\nend").should contain "def foo(*, x"
    end
  end

  describe "control flow" do
    it "translates if" do
      result = translate("if x\n  1\nend")
      result.should contain "if x"
      result.should contain "1"
      result.should contain "end"
    end

    it "translates if/else" do
      result = translate("if x\n  1\nelse\n  2\nend")
      result.should contain "if x"
      result.should contain "else"
      result.should contain "2"
    end
  end

  describe "Rails model source" do
    it "translates a model file structurally" do
      ruby = <<-RUBY
      class Article < ApplicationRecord
        has_many :comments, dependent: :destroy
        validates :title, presence: true
      end
      RUBY
      result = translate(ruby)

      # Structural elements preserved
      result.should contain "class Article < ApplicationRecord"
      result.should contain "has_many"
      result.should contain ":comments"
      result.should contain "dependent: :destroy"
      result.should contain "validates"
      result.should contain ":title"
      result.should contain "presence: true"
    end

    it "translates a controller file structurally" do
      ruby = <<-RUBY
      class CommentsController < ApplicationController
        before_action :set_article

        def create
          @comment = @article.comments.build(comment_params)
          if @comment.save
            redirect_to @article, notice: "Created."
          else
            redirect_to @article, alert: "Failed."
          end
        end

        private

        def set_article
          @article = Article.find(params.expect(:article_id))
        end
      end
      RUBY
      result = translate(ruby)

      result.should contain "class CommentsController < ApplicationController"
      result.should contain "before_action"
      result.should contain "def create"
      result.should contain "@article.comments.build"
      result.should contain "@comment.save"
      result.should contain "redirect_to"
      result.should contain "if"
      result.should contain "else"
      result.should contain "def set_article"
    end
  end

  describe "visibility" do
    it "applies a named visibility modifier to the earlier definition" do
      ruby = <<-RUBY
      class Document
        def try_require(type, name)
          name
        end
        protected :try_require
      end
      RUBY
      result = translate(ruby)
      result.should contain "protected def try_require"
      result.should_not contain "protected(:try_require)"
    end

    it "applies a named modifier to several definitions" do
      ruby = <<-RUBY
      class Parser
        def a
        end
        def b
        end
        private :a, :b
      end
      RUBY
      result = translate(ruby)
      result.should contain "private def a"
      result.should contain "private def b"
    end
  end
  describe "block-pass shorthand" do
    it "uses two parameters for a binary operator symbol" do
      result = translate("values.reduce(0, &:+)")
      result.should contain "__arg0 + __arg1"
      result.should_not contain "&.+"
    end

    it "keeps one parameter for an ordinary method symbol" do
      result = translate("values.map(&:to_s)")
      result.should contain "&.to_s"
    end
  end

  describe "method aliases" do
    it "adds a to_s(io) overload when aliasing a method to to_s" do
      result = translate("def render\n  \"x\"\nend\nalias to_s render")
      result.should contain "def to_s(*args)"
      result.should contain "def to_s(io : IO) : Nil"
      result.should contain "io << to_s"
    end
  end

  describe "forwarding super with a splat" do
    it "keeps the splat parameter as a Tuple for super while exposing an Array local" do
      result = translate("def initialize(*args, foo: 1)\n  super\nend")
      result.should contain "def initialize(*__railcar_rest__, foo = 1)"
      result.should contain "args = __railcar_rest__.to_a"
      result.should contain "super"
    end
  end
  describe "runtime symbols" do
    it "routes a non-literal to_sym through the finite-symbol helper" do
      result = translate("name.to_sym")
      result.should contain "Railcar.__to_sym(name)"
    end

    it "routes an interpolated symbol through the finite-symbol helper" do
      result = translate(%(:"item_\#{n}"))
      result.should contain "Railcar.__to_sym"
      result.should contain "item_"
    end
  end
end
