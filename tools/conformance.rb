#!/usr/bin/env ruby
# frozen_string_literal: true

# Conformance harness: measures how much Ruby the transpiler actually handles.
#
# Each case in conformance/cases/ is a self-contained Ruby program. Ruby is the
# oracle: the expected output is whatever `ruby` prints, so expectations can
# never drift from the truth and new cases cost nothing to add.
#
# Every case is graded through the whole pipeline, and each stage is reported
# separately, because "it failed" hides the difference between a translator gap,
# a codegen gap, a missing stdlib method, and a semantic mismatch:
#
#   TRANSPILE   Prism -> Crystal AST -> Crystal source (railcar --emit)
#   COMPILE     the emitted Crystal compiles (crystal build)
#   RUN         the resulting binary exits cleanly
#   MATCH       its stdout equals Ruby's
#
# Usage:
#   ruby tools/conformance.rb                # run everything
#   ruby tools/conformance.rb -f case        # only cases whose name matches
#   ruby tools/conformance.rb -v             # show compile/run errors
#   ruby tools/conformance.rb -j 8           # worker count (default 4)
#   ruby tools/conformance.rb --stats        # degraded-node table only
#   ruby tools/conformance.rb --update       # rewrite expected/*.txt

require "digest"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "tmpdir"

ROOT     = File.expand_path("..", __dir__)
RAILCAR  = File.join(ROOT, "build", "railcar")
CASES    = File.join(ROOT, "conformance", "cases")
EXPECTED = File.join(ROOT, "conformance", "expected")
WORK     = File.join(ROOT, "build", "conformance")

OPTIONS = { jobs: 4, filter: nil, verbose: false, stats_only: false, update: false, dir: CASES, json: false, baseline: nil, save_baseline: nil }

OptionParser.new do |o|
  o.banner = "usage: ruby tools/conformance.rb [options]"
  o.on("-f", "--filter PATTERN", "only cases matching PATTERN") { |v| OPTIONS[:filter] = v }
  o.on("-j", "--jobs N", Integer, "worker count (default 4)") { |v| OPTIONS[:jobs] = v }
  o.on("-v", "--verbose", "show compiler/runtime diagnostics") { OPTIONS[:verbose] = true }
  o.on("--stats", "report degraded node types and exit") { OPTIONS[:stats_only] = true }
  o.on("--update", "rewrite conformance/expected from the Ruby oracle") { OPTIONS[:update] = true }
  o.on("--json", "emit machine-readable JSON results") { OPTIONS[:json] = true }
  o.on("--baseline PATH", "compare current results against a saved JSON baseline") { |v| OPTIONS[:baseline] = File.expand_path(v, ROOT) }
  o.on("--save-baseline PATH", "write the current JSON baseline to PATH") { |v| OPTIONS[:save_baseline] = File.expand_path(v, ROOT) }
  o.on("-d", "--dir PATH", "case directory (default conformance/cases)") { |v| OPTIONS[:dir] = File.expand_path(v, ROOT) }
  o.on("-h", "--help") { puts o; exit 0 }
end.parse!

abort "build/railcar not found — run `make` first" unless File.executable?(RAILCAR)

# Each suite keeps its own expected outputs and compile cache.
SUITE = File.basename(OPTIONS[:dir])
EXPECTED_DIR = File.join(EXPECTED, SUITE)
FileUtils.mkdir_p([EXPECTED_DIR, WORK])

# Run a command, returning [combined output, success].
def run(*cmd, chdir: Dir.pwd, timeout: 120)
  out, status = Open3.capture2e(*cmd, chdir: chdir)
  [out, status.success?]
rescue Errno::ENOENT => e
  [e.message, false]
end

# Run a command with stdout and stderr kept apart. Needed for `--emit`, whose
# stdout is the generated program and whose stderr is the diagnostics.
def run_split(*cmd)
  out, err, status = Open3.capture3(*cmd)
  [out, err, status.success?]
rescue Errno::ENOENT => e
  ["", e.message, false]
end

# Run a program whose stdout is the observable result. Stderr warnings (Ruby
# literal-condition warnings, for example) are diagnostics, not program output,
# so they must not enter the oracle comparison.
def run_program(*cmd)
  out, err, status = Open3.capture3(*cmd)
  [out, err, status.success?]
rescue Errno::ENOENT => e
  ["", e.message, false]
end

# Ruby is the oracle.
def oracle(case_path)
  cached = File.join(EXPECTED_DIR, "#{File.basename(case_path, '.rb')}.txt")
  return File.read(cached) if File.exist?(cached) && !OPTIONS[:update]

  out, err, ok = run_program("ruby", case_path)
  unless ok
    warn "oracle failed (the case is broken, not the transpiler): #{case_path}\n#{out}#{err}"
    return nil
  end
  File.write(cached, out) if OPTIONS[:update] || !File.exist?(cached)
  out
end

# Compile the emitted Crystal, cached by content hash so an unchanged case is
# never rebuilt — `crystal build` spends most of its time on the prelude.
def compile(crystal_src)
  digest = Digest::SHA256.hexdigest(crystal_src)[0, 16]
  cached = File.join(WORK, "#{digest}.bin")
  return [nil, cached] if File.exist?(cached)

  src_path = File.join(WORK, "#{digest}.cr")
  File.write(src_path, crystal_src)
  out, ok = run("crystal", "build", "--no-debug", "-o", cached, src_path, timeout: 180)
  return [out || "compile failed", nil] unless ok && File.exist?(cached)

  [nil, cached]
end

def normalize(text)
  text.to_s.split("\n", -1).map(&:rstrip).join("\n").sub(/\n+\z/, "")
end

Result = Struct.new(:name, :stage, :detail, :degraded, keyword_init: true)

def evaluate(case_path)
  name = File.basename(case_path, ".rb")
  expected = oracle(case_path)
  return Result.new(name: name, stage: :ORACLE, detail: "case itself fails under ruby") unless expected

  # 1. TRANSPILE
  src, err, ok = run_split(RAILCAR, "--emit", case_path, "--stats")
  unless ok
    return Result.new(name: name, stage: :TRANSPILE, detail: src + err)
  end

  # `railcar --emit --stats` prints one line per distinct marker:
  #   T025 CaseNode: 3 -- case/when has no Crystal equivalent yet; ...
  degraded = err.scan(/^  (T\d{3} \w+): (\d+)/).to_h { |k, v| [k, v.to_i] }

  # 2. COMPILE
  err, binary = compile(src)
  return Result.new(name: name, stage: :COMPILE, detail: err, degraded: degraded) unless binary

  # 3. RUN
  actual, err, ok = run_program(binary)
  return Result.new(name: name, stage: :RUN, detail: actual + err, degraded: degraded) unless ok

  # 4. MATCH
  return Result.new(name: name, stage: :PASS, degraded: degraded) if normalize(actual) == normalize(expected)

  diff = "expected:\n#{normalize(expected)}\n\nactual:\n#{normalize(actual)}"
  Result.new(name: name, stage: :MATCH, detail: diff, degraded: degraded)
end

cases = Dir.glob(File.join(OPTIONS[:dir], "*.rb")).sort
cases = cases.select { |c| c.include?(OPTIONS[:filter]) } if OPTIONS[:filter]
abort "no cases in #{OPTIONS[:dir]}" if cases.empty?

results = []
mutex = Mutex.new
queue = cases.dup
workers = Array.new([OPTIONS[:jobs], cases.size].min) do
  Thread.new do
    loop do
      path = mutex.synchronize { queue.shift }
      break unless path
      result = begin
        evaluate(path)
      rescue StandardError => e
        Result.new(name: File.basename(path, ".rb"), stage: :HARNESS, detail: "#{e.class}: #{e.message}")
      end
      mutex.synchronize { results << result }
    end
  end
end
workers.each(&:join)

# Aggregate untranslated constructs across the corpus: the triage list,
# independent of whether the emitted code happens to compile. Translation
# never aborts, so this is the only measure of what was approximated.
degraded_total = Hash.new(0)
results.each { |r| (r.degraded || {}).each { |k, v| degraded_total[k] += v } }

if OPTIONS[:stats_only]
  puts "Untranslated constructs across #{results.size} cases:"
  if degraded_total.empty?
    puts "  (none)"
  else
    degraded_total.sort_by { |_, v| -v }.each { |k, v| puts format("  %-30s %d", k, v) }
  end
  exit 0
end

STAGES = %i[PASS MATCH RUN COMPILE TRANSPILE ORACLE HARNESS].freeze
counts = Hash.new(0)
results.each { |r| counts[r.stage] += 1 }

STAGE_RANK = {
  "PASS" => 5, "MATCH" => 4, "RUN" => 3, "COMPILE" => 2,
  "TRANSPILE" => 1, "ORACLE" => 0, "HARNESS" => 0,
}.freeze

payload = {
  cases: results.size,
  pass: counts[:PASS],
  stages: counts.transform_keys(&:to_s),
  degraded: degraded_total.sort_by { |_, v| -v }.to_h,
  results: results.sort_by(&:name).map do |r|
    {
      name: r.name,
      stage: r.stage.to_s,
      detail: r.detail,
      degraded: r.degraded || {},
    }
  end,
}

regressions = []
if OPTIONS[:baseline]
  baseline = JSON.parse(File.read(OPTIONS[:baseline]))
  baseline_stages = (baseline["results"] || []).to_h { |r| [r["name"], r["stage"]] }
  results.sort_by(&:name).each do |r|
    before = baseline_stages[r.name]
    next unless before
    if (STAGE_RANK[r.stage.to_s] || 0) < (STAGE_RANK[before] || 0)
      regressions << { name: r.name, before: before, now: r.stage.to_s }
    end
  end
end
payload[:regressions] = regressions unless regressions.empty?

if OPTIONS[:save_baseline]
  File.write(OPTIONS[:save_baseline], JSON.pretty_generate(payload) + "\n")
end

if OPTIONS[:json]
  payload[:regressions] = regressions unless regressions.empty?
  puts JSON.pretty_generate(payload)
  exit(regressions.empty? && !OPTIONS[:baseline] ? (counts[:PASS] == results.size ? 0 : 1) : (regressions.empty? ? 0 : 1))
end

puts "Conformance: #{results.size} cases  (#{counts[:PASS]} pass)"
puts
STAGES.each do |stage|
  next if counts[stage].zero? || stage == :PASS
  puts format("  %-9s %3d", stage, counts[stage])
end
puts

if counts[:PASS] != results.size
  puts "Failing:"
  results.reject { |r| r.stage == :PASS }.sort_by { |r| [r.stage.to_s, r.name] }.each do |r|
    puts format("  %-9s %s", r.stage, r.name)
    next unless OPTIONS[:verbose] && r.detail
    r.detail.to_s.lines.first(8).each { |l| puts "            #{l.chomp}" }
  end
  puts
end

unless degraded_total.empty?
  puts "Untranslated constructs (marked inline as TODO(railcar ...)):"
  degraded_total.sort_by { |_, v| -v }.each { |k, v| puts format("  %-30s %d", k, v) }
  puts
end

unless regressions.empty?
  puts "Regressions against baseline:"
  regressions.each do |r|
    puts format("  %-9s %s (was %s)", r[:now], r[:name], r[:before])
  end
  puts
end

pass_rate = (counts[:PASS] * 100.0 / results.size).round(1)
puts "Pass rate: #{pass_rate}%  (#{counts[:PASS]}/#{results.size})"
if OPTIONS[:baseline]
  exit(regressions.empty? ? 0 : 1)
else
  exit(counts[:PASS] == results.size ? 0 : 1)
end
