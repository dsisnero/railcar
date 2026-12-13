#!/usr/bin/env ruby
# frozen_string_literal: true

# Fetch and survey a corpus of real Ruby gems.
#
# Two tiers, because they answer different questions:
#
#   DRIVER gems are pure Ruby, dependency-free, deterministic, and string-in /
#   string-out. They can therefore be *executed*: transpile, compile, run a
#   driver script, and diff the output against Ruby's. This is the only tier
#   that can move the conformance number past COMPILE into RUN and MATCH.
#
#   CENSUS gems are too big, too dependency-heavy, or too non-deterministic to
#   execute, but still exercise real Ruby. They are only translated, to count
#   which constructs are missing. No compilation, no oracle.
#
# Reading the census: counts cascade. A marker is recorded for the unhandled
# node AND for every unmodelled descendant it falls back over, so
# InterpolatedRegularExpressionNode drags EmbeddedStatementsNode with it even
# though plain string interpolation is fully supported. Fix the parent and the
# children disappear. When two markers always appear together, treat the outer
# one as the real gap.
#
# Nothing here is committed: corpus/ is gitignored. HexaPDF in particular is
# AGPL-3.0, so it must never be vendored, only fetched on demand.
#
#   ruby tools/corpus.rb fetch            # download the corpus
#   ruby tools/corpus.rb census           # marker census over every lib/*.rb
#   ruby tools/corpus.rb census hexapdf   # just one gem
#   ruby tools/corpus.rb                  # fetch + census

require "fileutils"
require "open3"

ROOT   = File.expand_path("..", __dir__)
CORPUS = File.join(ROOT, "corpus")
RAILCAR = File.join(ROOT, "build", "railcar")

# Pinned: a corpus that drifts makes regressions indistinguishable from
# upstream changes.
GEMS = [
  # --- driver tier: executable, oracle-able ---
  { name: "builder",        version: "3.3.0",  tier: :driver },
  { name: "terminal-table", version: "4.1.0",  tier: :driver },
  { name: "mustache",       version: "1.1.3",  tier: :driver },
  { name: "kramdown",       version: "2.6.1",  tier: :driver },

  # --- census tier: translate only ---
  { name: "hexapdf",        version: "1.12.1", tier: :census, license: "AGPL-3.0" },
  { name: "rouge",          version: "5.1.0",  tier: :census },
]

def run(*cmd, chdir: ROOT)
  out, status = Open3.capture2e(*cmd, chdir: chdir)
  [out, status.success?]
end

def fetch(gem)
  dir = File.join(CORPUS, "#{gem[:name]}-#{gem[:version]}")
  return dir if Dir.exist?(dir)

  FileUtils.mkdir_p(CORPUS)
  out, ok = run("gem", "fetch", gem[:name], "--version", gem[:version], chdir: CORPUS)
  abort "fetch #{gem[:name]} failed:\n#{out}" unless ok

  out, ok = run("gem", "unpack", "#{gem[:name]}-#{gem[:version]}.gem", chdir: CORPUS)
  abort "unpack #{gem[:name]} failed:\n#{out}" unless ok
  dir
end

def census(gem, dir)
  files = Dir.glob(File.join(dir, "lib", "**", "*.rb")).sort
  return nil if files.empty?

  counts = Hash.new(0)
  clean = 0

  files.each do |file|
    # The emitted program is stdout; the marker summary is stderr.
    _stdout, stderr, _status = Open3.capture3(RAILCAR, "--emit", file, "--stats")
    markers = stderr.scan(/^  (T\d{3} \w+): (\d+)/)
    if markers.empty?
      clean += 1
    else
      markers.each { |marker, n| counts[marker] += n.to_i }
    end
  end

  { gem: gem, files: files.size, clean: clean, counts: counts }
end

command = ARGV[0] || "all"
only    = ARGV[1]

abort "build/railcar not found — run `make` first" unless File.executable?(RAILCAR)

selected = only ? GEMS.select { |g| g[:name] == only } : GEMS
abort "unknown gem #{only.inspect}; known: #{GEMS.map { |g| g[:name] }.join(", ")}" if selected.empty?

selected.each { |g| fetch(g) } if %w[fetch all].include?(command)

if %w[census all].include?(command)
  results = selected.map { |g| census(g, File.join(CORPUS, "#{g[:name]}-#{g[:version]}")) }.compact

  puts format("%-16s %6s %8s %8s  %s", "gem", "files", "clean", "markers", "tier")
  results.each do |r|
    total = r[:counts].values.sum
    puts format("%-16s %6d %8d %8d  %s",
      r[:gem][:name], r[:files], r[:clean], total,
      r[:gem][:tier].to_s + (r[:gem][:license] ? " (#{r[:gem][:license]})" : ""))
  end

  totals = Hash.new(0)
  results.each { |r| r[:counts].each { |k, v| totals[k] += v } }

  puts
  puts "Untranslated constructs across the corpus (fix from the top):"
  totals.sort_by { |_, v| -v }.first(20).each do |marker, n|
    puts format("  %-30s %d", marker, n)
  end
end
