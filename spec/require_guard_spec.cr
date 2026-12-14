require "spec"
require "compiler/crystal/syntax"
require "../src/filters/require_guard"
require "../src/filters/constant_hoist"
require "../src/generator/prism_translator"

def require_guard(ruby : String) : String
  Railcar::Notes.reset
  ast = Railcar::PrismTranslator.translate(ruby)
  ast = ast.transform(Railcar::RequireGuard.new)
  ast.transform(Railcar::ConstantHoist.new).to_s
end

describe Railcar::RequireGuard do
  it "unwraps a require guarded by rescue LoadError" do
    source = require_guard(<<-RUBY)
    module Rouge
      begin
        require 'rouge'
        AVAILABLE = true
        class Legacy
        end
      rescue LoadError, SyntaxError
        AVAILABLE = false
      end
    end
    RUBY
    source.should contain "AVAILABLE = true"
    source.should_not contain "AVAILABLE = false"
    source.should contain "class Legacy"
    source.should_not contain "rescue"
  end

  it "drops a dynamic require and its LoadError rescue" do
    source = require_guard(<<-RUBY)
    def try_require(type, name)
      require("kramdown/\#{type}/\#{name}")
      true
    rescue LoadError
      true
    end
    RUBY
    source.lines.any? { |l| l.strip.starts_with?("require(") }.should be_false
    source.should_not contain "rescue"
    source.should contain "true"
  end

  it "leaves a guard for another exception alone" do
    source = require_guard(<<-RUBY)
    def load_plugin
      begin
        require 'plugin'
        run
      rescue RuntimeError
        fallback
      end
    end
    RUBY
    source.should contain "rescue"
    source.should contain "require"
  end

  it "leaves a bare rescue alone even around require" do
    source = require_guard(<<-RUBY)
    begin
      require 'optional'
      available = true
    rescue
      available = false
    end
    RUBY
    source.should contain "rescue"
  end

  it "drops an autoload registration" do
    source = require_guard(<<-RUBY)
    module Parser
      autoload :Base, "parser/base"
    end
    RUBY
    source.should_not contain "autoload"
  end

  it "marks an autoload registration" do
    Railcar::Notes.reset
    ast = Railcar::PrismTranslator.translate(<<-RUBY)
    module Parser
      autoload :Base, "parser/base"
    end
    RUBY
    ast.transform(Railcar::RequireGuard.new)
    Railcar::Notes.all.map(&.node_type).should contain "Autoload"
  end

  it "marks the dropped guard" do
    Railcar::Notes.reset
    ast = Railcar::PrismTranslator.translate(<<-RUBY)
    begin
      require 'optional'
      AVAILABLE = true
    rescue LoadError
      AVAILABLE = false
    end
    RUBY
    ast.transform(Railcar::RequireGuard.new)
    Railcar::Notes.all.map(&.node_type).should contain "RequireGuard"
  end
end
