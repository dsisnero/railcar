# Resuming work

The first thing to read in a new session. It takes a few minutes to get back to
a known-good state.

## 1. Read where we are

- [`development.md`](development.md) — build commands, debugging tools, current
  direction.
- [`architecture.md`](architecture.md) — the pipeline and why it is shaped that
  way.
- [`coding-guidelines.md`](coding-guidelines.md) — the rules that keep the
  translator honest. Read this before changing a filter.

There is no separate status file: the curated state lives in this repo's commits
and in the two measurements below. Do not re-derive direction from git history
alone — read `development.md` first, then skim `git log`.

## 2. Confirm the working tree

```bash
git log --oneline -10
git status
```

## 3. Confirm a clean baseline

```bash
make test          # Crystal specs
make conformance   # Ruby -> Crystal conformance suite
make report        # per-gem driver status (fetches corpus on first run)
```

All three should be green or the failures should be ones you expect from the
last commit message. If `make test` is red, fix that before anything else.

## 4. Pick up the next item

The conformance suite and the corpus report both name their own next work:

- `make conformance` failing at `TRANSPILE` means the translator dropped a
  construct — check `railcar --emit FILE --stats` for the marker.
- failing at `COMPILE` means the emitted Crystal does not type-check — read the
  error, then decide between a rename, a shim, or a marker.
- failing at `RUN` or `MATCH` means the code compiles but behaves differently —
  the only stage where the difference is a *semantic* one.
- `make report` prints each driver gem's first blocker; that list is the
  shortest path to making real gems work.

## 5. What's next (reset snapshot)

Last known state after commit `21a7190`:

- `make test`: 516 examples, 0 failures.
- `make lint`: 108 files, 0 failures.
- `make verify GEM=liquid`: COMPILES, driver MATCH (`Hello ADA!`), 37 distinct
  marker kinds (1566 occurrences).
- `make verify GEM=terminal-table`: COMPILES, driver MATCH (5 lines).
- `make projects`: all 10 corpus gems generated; one shared
  `__railcar_shims.cr` per project; no AppleDouble `._*` output sidecars.
- `make conformance`: baseline 22/30 pass, with the same 8 pre-existing
  `COMPILE` failures as before the Liquid work (`040_hashes`, `070_exceptions`,
  `101_modules`, `110_assignments`, `180_enumerable_custom`,
  `190_pattern_matching`, `210_constants`, `230_pipelines`). Treat anything
  below this as a regression; fixing these is useful backlog, not a prerequisite
  for every change.

The direction is **idiomatic Crystal first**, not Ruby-runtime emulation. Start
in this order; details and Liquid shim debt are in
[`tools/ports/liquid/notes.md`](../tools/ports/liquid/notes.md) and
[`plans/liquid-gem-port.md`](../plans/liquid-gem-port.md):

1. **Reduce runtime-cast and shim debt in generated Crystal.** The largest
   Liquid markers are `ArgumentCast` (724), `NilStripped` (199), `TypeFallback`
   (149), `IvarAnnotated` (117), and `IvarAssignmentCast` (99). Improve static
   type inference/propagation so emitted code uses concrete Crystal types and
   casts only at true dynamic boundaries. Prefer typed hashes/NamedTuples,
   structs/enums, and explicit receiver types over `Railcar::Any` and
   `__to_hash`/`__to_array` casts where the shape is known.
2. **Replace the immutable-string mutation workaround with a Crystal idiom.**
   `StringAppend` currently lowers `x << y` / `output << y` to reassignment and
   Liquid shims manually propagate render return values. Introduce a general
   lowering toward `String::Builder` / `IO::Memory` (or an idiomatic buffer type)
   so generated code no longer needs return-value plumbing for string output.
3. **Finish Liquid from hand-port shims toward generated idiomatic Crystal.**
   Wire the full standard-filter dispatch in `StrainerTemplate#invoke` (currently
   only `upcase` and pass-through), expand `driver.rb` / `spec_driver.rb` to
   exercise tags, filters, parsing and rendering, and replace the Liquid shims
   in `tools/ports/liquid/shims.cr` with general lowerings where possible.
   Keep `make verify GEM=liquid` green after each step.
4. **Continue general translator quality from the next blocker, not markers
   alone.** For gem ports use `make report` and `make verify`; for language
   coverage use `make conformance` and `railcar --emit FILE --stats`. Prefer
   idiomatic Crystal lowerings and only add a shim for a documented porting gap.
   In particular, `InstanceOf`→`is_a?` (7 markers), `DynamicDispatch` (7),
   `RuntimeMetaprogramming` (5), and `ModulePrepend` (5) are places where
   clean static Crystal designs should replace Ruby-dynamic approximations.
5. **Clean up the port boundary.** When a Liquid shim becomes unnecessary after
   a general lowering, delete it and update
   `tools/ports/liquid/notes.md` + `plans/liquid-gem-port.md`. Port drivers must
   still match where compatibility is deliberately kept; intentional divergence
   must be documented rather than silently preserved.

Quick reset command sequence:

```bash
make lint
make test
make verify GEM=liquid
```

## 6. Before committing

See the definition of done in [`pr-workflow.md`](pr-workflow.md).
