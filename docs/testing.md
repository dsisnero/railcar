# Testing

Three measurements, each answering a different question. Use the one that
matches what you changed.

## `make test` — the code still works

```bash
make test
```

Runs the Crystal spec suite (unit tests for the translator, filters, emitters,
extractors and runtime). This is the fast gate; it should be green before and
after every change.

## `make conformance` — Ruby still runs

```bash
make conformance            # all cases
ruby tools/conformance.rb -f arrays -v
ruby tools/conformance.rb --stats
```

`conformance/cases/` holds self-contained Ruby programs. **Ruby is the oracle**:
a case passes only when the transpiled Crystal compiles, runs, and prints
exactly what `ruby` prints. There are no hand-written expectations to drift.

Each case is graded at four independent stages, because "it failed" hides very
different problems:

| Stage | Meaning | Who fixes it |
|-------|---------|--------------|
| `TRANSPILE` | Prism → Crystal AST → source | the translator |
| `COMPILE` | the emitted Crystal builds | renames, shims, typing |
| `RUN` | the binary exits cleanly | runtime / lowering |
| `MATCH` | stdout equals Ruby's | semantics |

Adding a case: write `conformance/cases/NNN_name.rb` (deterministic, no gems,
no network, prints to stdout), then `ruby tools/conformance.rb --update`.
Full detail: [`../conformance/README.md`](../conformance/README.md).

## `make report` / `make census` — real gems

```bash
make corpus     # fetch the pinned gem corpus (first run only)
make census     # marker counts per gem
make report     # per-gem driver status: what each one needs next
```

`tools/corpus.rb` drives real gems. Two tiers:

- **driver** — pure Ruby, dependency-free, deterministic, *executable*. A driver
  script forces instantiation, because Crystal infers instance variable types
  lazily and an unused class hides its own errors.
- **census** — too large or too framework-bound to run, but useful as pressure
  on syntax coverage.

`make report` compiles each driver gem, reads the error the compiler reports, and
applies whichever fix that error supports (ivar annotation, type widening, or an
API stub), then repeats. Its output is the shortest list of what to work on.

### Execute a versioned gem port

```bash
ruby tools/corpus.rb verify terminal-table
# or
make verify GEM=terminal-table
```

`verify` runs a committed port end to end: fresh-missing fetch, spec
observations via `tools/observe.rb`, combined translation with versioned
annotations/shims, compilation, and an exact Ruby vs Crystal driver stdout
comparison. Port inputs live under `tools/ports/<gem>/`. Full workflow:
[`gem-porting.md`](gem-porting.md).

**Read the census carefully.** Counts cascade: a marker is recorded for the
unhandled node *and* for every unmodelled descendant it falls back over, so
fixing a parent removes several children. When two markers always appear
together, the outer one is the real gap.

## Type hints from RBS, Sorbet and Tapioca

If a project already carries types, collect them into Railcar's annotation
inputs with `tools/type_hints.rb`:

```bash
ruby tools/type_hints.rb --root path/to/repo \
  --observations build/hints/obs.json --annotations build/hints/ann.json
build/railcar --emit lib/thing.rb \
  --observations build/hints/obs.json --annotations build/hints/ann.json
```

It reads inline RBS comments (`#:` / `# @rbs`), `.rbs` files, Sorbet `sig`
blocks and Tapioca-generated RBIs with their YARD `@param` / `@return`
comments. Full detail and limits: [`type-hints.md`](type-hints.md).

## Choosing what to test

Corpus diversity matters more than corpus size. A modern Rails engine
(`solid_cache`) surfaced no new syntax at all; a denser, metaprogrammed
codebase (`sequel`) surfaced three node types within minutes. Pick gems for
contrast.
