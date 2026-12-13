require "./generator/app_generator"
require "./generator/rbs_generator"
require "./generator/source_parser"
require "./generator/prism_translator"
require "./filters/ruby_methods"
require "compiler/crystal/formatter"

# Ensure Crystal stdlib is findable at runtime for semantic analysis.
# CRYSTAL_STDLIB is set as an env var during `make` and baked in via macro.
CRYSTAL_STDLIB_PATH = {{ env("CRYSTAL_STDLIB") || "" }}
unless CRYSTAL_STDLIB_PATH.empty?
  ENV["CRYSTAL_PATH"] ||= "lib:#{CRYSTAL_STDLIB_PATH}"
end

# Single-file mode: translate one Ruby file to Crystal on stdout.
#
#   railcar --emit file.rb          # Crystal source on stdout
#   railcar --emit file.rb --stats  # also report degraded node types
#
# This is the entry point the conformance harness uses, and the most
# direct way to see what the transpiler does with a piece of Ruby.
if idx = ARGV.index("--emit")
  path = ARGV[idx + 1]?
  unless path && File.exists?(path)
    STDERR.puts "railcar --emit: no such file: #{path.inspect}"
    exit 1
  end

  source = File.read(path)
  begin
    ast = Railcar::PrismTranslator.translate(source, path)
  rescue ex
    STDERR.puts "railcar: parse failed: #{ex.message}"
    exit 2
  end

  # Crystal-target Ruby compatibility renames (e.g. .length -> .size).
  ast = ast.transform(Railcar::RubyMethods.new)

  crystal = ast.to_s
  crystal = (Crystal.format(crystal) rescue crystal)
  print crystal
  print "\n" unless crystal.ends_with?('\n')

  if ARGV.includes?("--stats") && !Railcar::PrismTranslator.unhandled.empty?
    STDERR.puts "railcar: degraded node types:"
    Railcar::PrismTranslator.unhandled.to_a.sort_by { |_, n| -n }.each do |name, count|
      STDERR.puts "  #{name}: #{count}"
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
