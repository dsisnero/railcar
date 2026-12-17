require "spec"
require "compiler/crystal/syntax"
require "../src/generator/prism_translator"
require "../src/generator/schema_extractor"
require "../src/generator/model_extractor"
require "../src/generator/crystal_emitter"
require "../src/filters/model_boilerplate"
require "../src/filters/model_boilerplate_python"
require "../src/emitter/go/cr2go"
require "../src/emitter/rust/cr2rs"
require "../src/emitter/elixir/cr2ex"

SCOPE_MODEL_SOURCE = <<-RUBY
class Article < ApplicationRecord
  scope :recent, -> { order(created_at: :desc) }
  scope :latest, -> { order(created_at: :desc).limit(5) }
  scope :published, -> { where(published: true) }
  scope :by_author, ->(author) { where(author_id: author).order(created_at: :desc) }
  scope :by_title, ->(title) { where("title = ?", title) }
  scope :complex, -> { where.not(published: false) }
end
RUBY

module ModelScopeSpecHelper
  def self.schema : Railcar::TableSchema
    Railcar::TableSchema.new("articles", [
      Railcar::Column.new("id", "integer"),
      Railcar::Column.new("title", "string"),
      Railcar::Column.new("body", "text"),
      Railcar::Column.new("author_id", "integer"),
      Railcar::Column.new("published", "boolean"),
      Railcar::Column.new("created_at", "datetime"),
      Railcar::Column.new("updated_at", "datetime"),
    ])
  end

  def self.model : Railcar::ModelInfo
    Railcar::ModelExtractor.extract(SCOPE_MODEL_SOURCE).not_nil!
  end

  def self.empty_class_ast : Crystal::ClassDef
    Railcar::PrismTranslator.translate("class Article < ApplicationRecord\nend").as(Crystal::ClassDef)
  end
end

describe Railcar::ModelExtractor do
  it "extracts scope declarations with query details" do
    scopes = ModelScopeSpecHelper.model.scopes
    scopes.map(&.name).should eq ["recent", "latest", "published", "by_author", "by_title", "complex"]

    recent = scopes[0]
    recent.params.should eq [] of String
    recent.conditions.should be_empty
    recent.orders.map { |o| {o.column, o.direction} }.should eq [{"created_at", "DESC"}]
    recent.limit.should be_nil
    recent.supported.should be_true

    latest = scopes[1]
    latest.limit.should eq 5_i64

    published = scopes[2]
    published.conditions.size.should eq 1
    published.conditions[0].column.should eq "published"
    published.conditions[0].value_kind.should eq "bool"
    published.conditions[0].value.should eq "true"

    by_author = scopes[3]
    by_author.params.should eq ["author"]
    by_author.conditions[0].value_kind.should eq "param"
    by_author.conditions[0].column.should eq "author_id"
    by_author.conditions[0].value.should eq "author"
    by_author.orders[0].column.should eq "created_at"
    by_author.orders[0].direction.should eq "DESC"

    by_title = scopes[4]
    by_title.conditions[0].column.should eq "title"
    by_title.conditions[0].value_kind.should eq "param"
    by_title.conditions[0].value.should eq "title"

    scopes[5].supported.should be_false
  end
end

describe "Model scopes emission" do
  schema = ModelScopeSpecHelper.schema
  model = ModelScopeSpecHelper.model
  class_ast = ModelScopeSpecHelper.empty_class_ast

  it "emits Crystal class methods from the translated scope body" do
    source = Railcar::CrystalEmitter.generate(schema, model)
    source.should contain "def self.recent"
    source.should contain "order(created_at: :desc)"
    source.should contain "limit(5)"
    source.should contain "def self.by_author(author)"
    source.should contain "where(author_id: author)"

    filtered = class_ast.transform(Railcar::ModelBoilerplate.new(schema, model)).to_s
    filtered.should contain "def self.recent"
    filtered.should contain "where(\"title = ?\", title)"
  end

  it "emits Python/TypeScript-ready scope_query methods" do
    filtered = class_ast.transform(Railcar::ModelBoilerplatePython.new(schema, model)).to_s
    filtered.should contain "def self.recent"
    filtered.should contain "self.scope_query({}, \"created_at DESC\", nil)"
    filtered.should contain "def self.latest"
    filtered.should contain "self.scope_query({}, \"created_at DESC\", 5)"
    filtered.should contain "def self.published"
    filtered.should contain "self.scope_query({\"published\" => true}, nil, nil)"
    filtered.should contain "def self.by_author(author)"
    filtered.should contain "self.scope_query({\"author_id\" => author}, \"created_at DESC\", nil)"
  end

  it "emits Go query functions" do
    filtered = class_ast.transform(Railcar::ModelBoilerplatePython.new(schema, model)).as(Crystal::ClassDef)
    source = Railcar::Cr2Go::Emitter.new.emit_model(filtered, "Article", schema, "blog", nil, model.scopes)
    source.should contain "func RecentArticles() ([]*Article, error)"
    source.should contain "railcar.Query(func() *Article { return NewArticle() }, \"articles\", map[string]any{}, \"created_at DESC\", 0)"
    source.should contain "func LatestArticles() ([]*Article, error)"
    source.should contain "func ByAuthorArticles(author int64) ([]*Article, error)"
    source.should contain "map[string]any{\"author_id\": author}"
    source.should contain "func ByTitleArticles(title string) ([]*Article, error)"
    source.should_not contain "ComplexArticles"
  end

  it "emits Rust query functions" do
    filtered = class_ast.transform(Railcar::ModelBoilerplatePython.new(schema, model)).as(Crystal::ClassDef)
    source = Railcar::Cr2Rs::Emitter.new.emit_model(filtered, "Article", schema, "blog", nil, model.scopes)
    source.should contain "pub fn recent_articles() -> Result<Vec<Article>, String>"
    source.should contain "railcar::query::<Article>(&[], \"created_at DESC\", None)"
    source.should contain "pub fn latest_articles() -> Result<Vec<Article>, String>"
    source.should contain "Some(5)"
    source.should contain "pub fn published_articles() -> Result<Vec<Article>, String>"
    source.should contain "Value::Integer(1)"
    source.should contain "pub fn by_author_articles(author: i64) -> Result<Vec<Article>, String>"
    source.should contain "Value::Integer(author)"
    source.should contain "pub fn by_title_articles(title: &str) -> Result<Vec<Article>, String>"
    source.should contain "Value::Text(title.to_string())"
    source.should_not contain "complex_articles"
  end

  it "emits Elixir query functions" do
    source = Railcar::Cr2Ex::Emitter.new("Blog").emit_model(class_ast, "Article", schema, model.scopes)
    source.should contain "def recent() do"
    source.should contain "scope_query(%{}, \"created_at DESC\", nil)"
    source.should contain "def published() do"
    source.should contain "scope_query(%{\"published\" => true}, \"id\", nil)"
    source.should contain "def by_title(title) do"
    source.should contain "scope_query(%{\"title\" => title}, \"id\", nil)"
    source.should_not contain "def complex"
  end
end
