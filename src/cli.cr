require "./generator/app_generator"
require "./generator/rbs_generator"
require "./generator/source_parser"
require "./generator/prism_translator"
require "./filters/ruby_methods"
require "./filters/index_access"
require "./filters/attribute_reads"
require "./filters/ivar_annotations"
require "./filters/recursive_lambdas"
require "./filters/top_level_includes"
require "./filters/forwardable"
require "./filters/module_functions"
require "./filters/keyword_arguments"
require "./filters/argument_casts"
require "./filters/attribute_types"
require "./filters/nil_stripping"
require "./filters/unsupported_stubs"
require "./filters/empty_collection_types"
require "./filters/apply_observations"
require "./generator/observation_types"
require "./generator/prelude"
require "./generator/type_inference"
require "json"
require "./generator/comment_emitter"
require "compiler/crystal/formatter"

# Ensure Crystal stdlib is findable at runtime for semantic analysis.
# CRYSTAL_STDLIB is set as an env var during `make` and baked in via macro.
CRYSTAL_STDLIB_PATH = {{ env("CRYSTAL_STDLIB") || "" }}
unless CRYSTAL_STDLIB_PATH.empty?
  ENV["CRYSTAL_PATH"] ||= "lib:#{CRYSTAL_STDLIB_PATH}"
end

# Semantic inference mode: read Crystal source and report the types Crystal
# infers for it. This is the feedback half of the two-pass loop -- see
# src/generator/type_inference.cr.
if idx = ARGV.index("--infer")
  path = ARGV[idx + 1]?
  unless path && File.exists?(path)
    STDERR.puts "railcar --infer: no such file: #{path.inspect}"
    exit 1
  end

  result = Railcar::TypeInference.run(File.read(path), path)
  if error = result.error
    STDERR.puts "railcar: semantic analysis failed: #{error.lines.first?}"
    exit 2
  end

  puts JSON.build(indent: 2) { |json| result.types.to_json(json) }
  STDERR.puts "railcar: resolved #{result.size} type(s) across #{result.types.size} method(s)"
  exit 0
end

# Single-file mode: translate one Ruby file to Crystal on stdout.
#
#   railcar --emit file.rb          # Crystal source on stdout
#   railcar --emit file.rb --stats  # also print the triage list on stderr
#
# Translation never aborts on a construct it does not understand: the output
# is always produced, and every approximation is marked inline with a
# TODO(railcar ...) comment. This is the entry point the conformance harness
# uses, and the most direct way to see what the transpiler does with a file.
# Runtime type observations (see tools/observe.rb). Optional: without them,
# untyped parameters stay untyped.
annotations_path = begin
  index = ARGV.index("--annotations")
  if index
    value = ARGV[index + 1]?
    ARGV.delete_at(index + 1)
    ARGV.delete_at(index)
    value
  end
end

observations_path = begin
  index = ARGV.index("--observations")
  if index
    value = ARGV[index + 1]?
    ARGV.delete_at(index + 1)
    ARGV.delete_at(index)
    value
  end
end

if idx = ARGV.index("--emit")
  path = ARGV[idx + 1]?
  unless path && File.exists?(path)
    STDERR.puts "railcar --emit: no such file: #{path.inspect}"
    exit 1
  end

  source = File.read(path)
  Railcar::Notes.reset

  crystal = begin
    ast = Railcar::PrismTranslator.translate(source, path)
    # Externally supplied instance variable types (tools/annotate.rb).
    if path = annotations_path
      ast = ast.transform(Railcar::IvarAnnotations.new(Railcar::IvarAnnotations.load(path)))
    end

    # A self-referential lambda has no Crystal form as written.
    # Order matters: keyword folding runs first, or it would rewrite the
    # named argument in a call that a later pass generated.
    ast = ast.transform(Railcar::KeywordArguments.new)
    ast = ast.transform(Railcar::Forwardable.new)
    ast = ast.transform(Railcar::ModuleFunctions.new)
    ast = ast.transform(Railcar::TopLevelIncludes.new)
    ast = ast.transform(Railcar::RecursiveLambdas.new)
    # Crystal-target Ruby compatibility renames (e.g. .length -> .size).
    ast = ast.transform(Railcar::RubyMethods.new)
    ast = ast.transform(Railcar::IndexAccess.new)
    ast = ast.transform(Railcar::AttributeReads.new)
    # Observed parameter types, before literal inference so the annotations can
    # feed it. Then Ruby's untyped collections get their element type.
    observed_returns = {} of String => String
    observed_classes = Set(String).new
    if path = observations_path
      observations = Railcar::ObservationTypes.load(path)
      ast = ast.transform(Railcar::ApplyObservations.new(observations))
      ast = ast.transform(Railcar::AttributeTypes.new(observations))
      observed_returns = observations.returns
      observed_classes = observations.observed_classes
    end
    ast = Railcar::EmptyCollectionTypes.apply(ast, observed_returns)
    ast = ast.transform(Railcar::ArgumentCasts.new)
    ast = ast.transform(Railcar::NilStripping.new)
    ast = ast.transform(Railcar::UnsupportedStubs.new)
    source = Railcar::Comments.emit(ast)
    Railcar::Prelude.inject(source, observed_classes)
  rescue ex
    # Unparseable input is the one case with nothing to emit. Record it so the
    # caller still learns what happened, and produce a compilable stub.
    STDERR.puts "railcar: parse failed: #{ex.message}"
    STDERR.puts "railcar: emitting a stub for #{path}"
    "# railcar: could not parse #{path}\n# #{ex.message.try(&.gsub('\n', ' '))}\n"
  end

  crystal = (Crystal.format(crystal) rescue crystal)
  print crystal
  print "\n" unless crystal.ends_with?('\n')

  if ARGV.includes?("--stats")
    if Railcar::Notes.empty?
      STDERR.puts "railcar: fully translated (no approximations)"
    else
      STDERR.puts "railcar: #{Railcar::Notes.all.size} untranslated construct(s):"
      Railcar::Notes.summary.each do |marker, _node_type, count, reason|
        STDERR.puts "  #{marker}: #{count} -- #{reason}"
      end
    end
  end
  exit 0
end

# Target aliases — maps flags and file extensions to canonical names.
TARGET_ALIASES = {
  "crystal" => "crystal",
  "cr"      => "crystal",
  "rbs"     => "rbs",
}

# Detect target from ARGV flags (--cr, --target=rbs, etc.)
target = "crystal"
ARGV.reject! do |arg|
  case arg
  when /^--target=(.+)$/
    name = TARGET_ALIASES[$1]?
    if name
      target = name
      true
    else
      STDERR.puts "Unknown target: #{$1}"
      STDERR.puts "Available targets: #{TARGET_ALIASES.keys.join(", ")}"
      exit 1
    end
  when /^--(.+)$/
    name = TARGET_ALIASES[$1]?
    if name
      target = name
      true
    else
      false  # keep unknown flags (future use)
    end
  else
    false
  end
end

if ARGV.size < 2
  STDERR.puts "Usage: railcar [--target=<target>] <rails-app-dir> <output-dir>"
  STDERR.puts "Targets: crystal (default), rbs"
  STDERR.puts "Aliases: --cr, --crystal, --rbs"
  exit 1
end

rails_dir = ARGV[0]
output_dir = ARGV[1]

unless Dir.exists?(rails_dir)
  STDERR.puts "Rails app directory not found: #{rails_dir}"
  exit 1
end

case target
when "crystal"
  generator = Railcar::AppGenerator.new(rails_dir, output_dir)
  generator.generate
when "rbs"
  app = Railcar::AppModel.extract(rails_dir)
  Railcar::RbsGenerator.new(app, rails_dir).generate(output_dir)
end
