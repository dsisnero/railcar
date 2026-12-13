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
```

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
collects it across the corpus:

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

Measured on 2026-12-13, after the Crystal-only cleanup:

```
25 cases, 1 pass (4.0%)

  COMPILE   24
```

Two things worth reading from that:

- **Nothing fails at `TRANSPILE`.** Translation never aborts on a construct it
  doesn't understand, so the emitted code is syntactically valid Crystal. It
  fails to *type-check*, because Ruby's core API and Crystal's diverge in names
  and in types (`String#include?` vs `includes?`, `Integer` vs `Int`, Ruby's
  `[]` slice with two arguments, nil unions). Partial translation is the point:
  the approximation is emitted, marked, and can be triaged.
- **The first passing case is `240_string_length_multibyte`**, which pins
  `String#length` → `String#size` across ASCII, Latin-1, CJK and emoji. It is
  the only mapping implemented so far, and it exists to prove the loop works
  end to end: Ruby oracle → transpile → compile → run → identical output.

Top degraded node types across the corpus, i.e. the syntax still to build:

```
RangeNode  34   LocalVariableTargetNode 30   InNode 10   WhenNode 9
ModuleNode  8   YieldNode 8                  ConstantWriteNode 7
RescueNode  7   RegularExpressionNode 6      MultiWriteNode 6
```

## The dynamic suite

`conformance/dynamic/` (not yet populated) holds cases whose semantics need the
dynamic tier: `send`, `define_method`, `method_missing`,
`instance_variable_get/set`, `Struct.new`, open classes, `eval`. They are kept
separate so the static suite can reach 100% without pretending those cases pass.

```bash
ruby tools/conformance.rb -d conformance/dynamic
```
