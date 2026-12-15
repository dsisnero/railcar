# Conformance suite

This measures the only thing the project actually promises: **does arbitrary
Ruby transpile to Crystal that compiles and behaves the same?**

Without a number, "supports all Ruby" is unfalsifiable. This is the number.

## The oracle is Ruby

Every case in `cases/` is a self-contained, deterministic Ruby program. The
expected output is whatever `ruby` prints — there are no hand-written
expectations to drift out of sync. Adding a case costs one file.

```bash
make conformance                    # run every case
ruby tools/conformance.rb -f arrays # one family
ruby tools/conformance.rb -v        # show compiler diagnostics
ruby tools/conformance.rb --stats   # syntax-coverage census only
ruby tools/conformance.rb --update  # regenerate expected outputs
ruby tools/conformance.rb --json    # machine-readable per-case results
ruby tools/conformance.rb --save-baseline build/conformance-baseline.json
ruby tools/conformance.rb --baseline build/conformance-baseline.json
```

`--baseline` exits 0 when no case moved to an earlier stage than the saved
baseline (while still printing the current failures), so CI can distinguish
already-failing cases from regressions. `--json` includes per-case stages,
details and marker counts.

## Four stages, reported separately

A case is graded through the whole pipeline, and each stage is counted
independently because "it failed" hides very different problems:

| Stage | Meaning | Who fixes it |
|-------|---------|--------------|
| `TRANSPILE` | Prism → Crystal AST → Crystal source | the translator |
| `COMPILE` | the emitted Crystal builds | translator, method map, `ruby_compat` shim |
| `RUN` | the binary exits cleanly | runtime / lowering passes |
| `MATCH` | stdout equals Ruby's | semantics |

A `COMPILE` failure is a *name or type* problem (wrong method name, missing
stdlib, untyped nil). A `MATCH` failure is a *semantics* problem — the worst
kind, because the program ran and lied.

## Untranslated constructs: markers, not failures

The transpiler never refuses to produce output. A construct it can't handle
faithfully is emitted as the best approximation available, with a marker comment
placed immediately above the code it affects:

```crystal
# TODO(railcar T025 CaseNode) app/x.rb:12:3 -- case/when has no Crystal
#   equivalent yet; branches were emitted as sequential expressions, so EVERY
#   branch may execute
```

Each file also gets a header summarising every distinct marker it contains.
Marker codes come from the Prism node type id (`T025` = `CaseNode`), which is
stable across Prism releases, so `grep T025` finds every occurrence of the same
gap no matter which project it appears in.

This is deliberate: hard errors stop you from seeing how much *else* would have
translated. Markers let a whole app compile, run, and be inspected, with the
approximations visible at the exact lines that need work.

`railcar --emit --stats` prints the aggregated triage list, and the harness
collects it across the corpus. `railcar --emit FILE --stats --json` prints the
same ledger as JSON on stderr (per-marker counts and per-occurrence file/line
plus a kind: `approximation`, `compile_blocker`, or `semantic_divergence`),
leaving stdout as the generated Crystal source:

```
$ ruby tools/conformance.rb --stats
Untranslated constructs across 25 cases:
  T122 RangeNode                 34
  T097 LocalVariableTargetNode   30
  T071 InNode                    10
```

That is the layer-1 work queue, in frequency order, independent of which cases
happen to compile. Fix from the top.

**Counts cascade, so read them with care.** A marker is recorded for the
unhandled node *and* for every unmodelled descendant it falls back over.
`InterpolatedRegularExpressionNode` drags `EmbeddedStatementsNode` along with it
even though plain string interpolation is fully supported — fixing the regex
removes both. When two markers always appear together, the outer one is the
real gap.

## Corpus: real gems

```bash
make corpus          # fetch pinned gems + census
make census          # census only (already fetched)
ruby tools/corpus.rb census hexapdf
```

Two tiers, because they answer different questions. **Driver** gems are pure,
dependency-free, deterministic and string-in/string-out, so they can be
executed: transpile, compile, run, diff against Ruby. **Census** gems are too
big or too non-deterministic to execute but still exercise real Ruby, so they
are only translated to count gaps.

Driver tier: `builder`, `terminal-table`, `mustache`, `kramdown`.
Census tier: `hexapdf`, `rouge`.

`corpus/` is gitignored and never committed — HexaPDF is AGPL-3.0 and must not
be vendored, and pinning versions keeps regressions distinguishable from
upstream drift.

Measured across 652 files in 6 gems, 6 translate cleanly. Driver-tier census
(81 files, ~550 markers):

```
T104 ModuleNode            68    T146 UnlessNode            30
T044 ConstantWriteNode     44    T132 ReturnNode            25
T125 RegularExpressionNode 39    T122 RangeNode             24
T114 OrNode                34    T106 MultiWriteNode        23
T004 AndNode               31    T020 CallOperatorWriteNode 19
```

Note what this says about the shape of the work: the biggest missing pieces are
`module`, `CONSTANT = …`, `&&`/`||`, `unless`, `return` and regex literals — not
exotic corners of the language. Most are a handful of lines each in the
translator.

## Adding a case

1. Write `cases/NNN_name.rb` — self-contained, deterministic, prints to stdout.
   No gems, no network, no clock, no temp files.
2. `ruby cases/NNN_name.rb` must exit 0 and print stable output.
3. `ruby tools/conformance.rb --update` to record the oracle output.
4. Commit both.

Keep each case tight: one family of behavior per file makes failures point at
a cause. A case that fails should fail for one reason.

## Baseline

Measured after multiple assignment, regex literals, method signatures and
empty-collection inference landed:

```
28 cases, 4 pass (14.3%)

  COMPILE   24
```

Most remaining failures are `COMPILE`, and for a specific reason: Ruby is
untyped where Crystal is not. The recurring shapes are

- a parameter whose type is only knowable from its call sites
  (`def initialize(options)` then `options.fetch :value`),
- a Ruby class used as a value (`Hash === options`, `Integer === 4`),
- `[]`/`{}` with no inferable element type.

Those are type-inference problems, not missing syntax. Syntax coverage has
moved far faster than execution because of it.

### Types from running the code

`tools/observe.rb` runs a gem's own test suite under `TracePoint` and records
what each parameter received and what each method returned. `--observations`
feeds that to the transpiler, which attaches the types as Crystal parameter
restrictions and uses them as evidence for empty collections:

```crystal
def initialize(options)
# becomes
def initialize(options : Hash(Symbol, Int32 | String | Symbol) | Nil = nil)
```

Nothing standard does this: `rbs prototype rb` is static and everything is
`untyped`; `rbs prototype runtime` loads the code but only introspects arity;
TypeProf infers from call sites but is static, and 0.31.1 is inert on Ruby 4.0.

The remaining inference gap is a parameter observed *only* as an empty
container. `Style#initialize(options)` was called 298 times, always with `{}`,
so there is no key or value evidence and a bare `Hash` has no Crystal spelling.
Inference cannot close that; it needs a fallback value type.

Corpus census (652 files, 174 translating cleanly):

```
gem               files  clean  markers
builder               6      3       34
terminal-table       10      5       43
mustache             10      4       42
kramdown             55     11      329
hexapdf             260     76     2092   (census, AGPL-3.0)
rouge               301     75     1475   (census)
```

The largest remaining driver-tier markers are regex literals, multiple
assignment and `case/when` — but terminal-table is blocked not by those, it is
blocked by an untyped parameter (see above), which is the dynamic tier's
problem.

## The dynamic suite

`conformance/dynamic/` (not yet populated) holds cases whose semantics need the
dynamic tier: `send`, `define_method`, `method_missing`,
`instance_variable_get/set`, `Struct.new`, open classes, `eval`. They are kept
separate so the static suite can reach 100% without pretending those cases pass.

```bash
ruby tools/conformance.rb -d conformance/dynamic
```
