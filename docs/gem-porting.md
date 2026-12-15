# Porting a Ruby gem

This is the repeatable workflow for taking a real Ruby gem through
transpile → compile → run → stdout match against Ruby.

Corpus sources live under `corpus/` (gitignored). Per-gem port inputs live
under `tools/ports/<gem>/` (committed).

## Files in a port

```text
tools/ports/terminal-table/
  port.json        # observation prefix, require name, artifact paths
  driver.rb        # deterministic stdout oracle run under Ruby and Crystal
  spec_driver.rb   # runs the gem's own specs under tools/observe.rb
  annotations.json # ivar types that observations could not prove
  shims.cr         # documented hand ports appended after the translated gem
  notes.md         # what is shimmed, divergent, or still marked
```

`port.json` shape:

```json
{
  "prefix": "Terminal",
  "require": "terminal-table",
  "driver": "driver.rb",
  "observe": "spec_driver.rb",
  "annotations": "annotations.json",
  "shims": "shims.cr"
}
```

## Workflow

```bash
make                                   # build build/railcar
ruby tools/corpus.rb fetch terminal-table
ruby tools/corpus.rb port liquid       # show resolved port artifact paths
ruby tools/corpus.rb verify terminal-table
# or
make verify GEM=terminal-table
```

Port artifacts are discovered by convention under `tools/ports/<gem>/`
(`driver.rb`, `spec_driver.rb`, `annotations.json`, `shims.cr`), so adding a
spec object driver or shim does not require editing JSON. `port.json` is only
needed for overrides such as the observation `prefix`, a different `require`
name, or non-default paths. The port helper is implemented in Ruby in
`tools/corpus.rb`; do not edit `port.json` with ad hoc Python/shell snippets.

`verify`:

1. Ensures the source tree exists in `corpus/<gem>-git` (or fetch/unpack it
   manually when network access blocks git; the source tree is what matters).
2. Runs `spec_driver.rb` under `tools/observe.rb`, writing spec-derived
   observations to `build/corpus/<gem>.observations.json`.
3. Builds one combined Ruby translation unit in dependency order from `lib/`
   (so keyword definitions, constructor signatures, and class paths are visible
   across files), and runs `railcar --emit --stats` with the observations and
   versioned annotations.
4. Appends `shims.cr` and `driver.rb`, compiles the Crystal binary, and runs
   both the Ruby and Crystal drivers.
5. Compares stdout exactly and exits nonzero on mismatch. Outputs are saved in
   `build/corpus/<gem>/` (`ruby.out`, `crystal.out`, `compile.log`).

## What goes in each artifact

### Observations (`tools/observe.rb`)

Run the gem's own test suite, not just the driver, so parameter and return types
come from real usage. A driver-only observation run usually leaves branches and
optional values unobserved.

### Annotations (`annotations.json`)

Crystal cannot infer some instance-variable types from the translated code.
Annotations assert a type and are marked `T000 IvarAnnotated` in emitted code.
Use the compiler error loop (`tools/corpus.rb annotate`) as evidence; avoid
`Railcar::Any` for containers unless the shape truly is erased.

### Shims (`shims.cr`)

Shims are appended after the gem classes so they can reopen classes and add
methods (for example `Style#on_change`, a missing base-class method, or an
external dependency like `Unicode::DisplayWidth`). Every shim must say what Ruby
feature it replaces and any divergence. Irreducible runtime metaprogramming
(`define_singleton_method`, `instance_eval`, `instance_variable_get`) belongs
here, not in the translator as a silent approximation.

Shims are debt, not the objective. Prefer generating idiomatic Crystal; only add
a shim for a documented porting gap, and do not use one to emulate Ruby quirks at
the cost of clean Crystal. For behavior a port deliberately keeps, `verify` must
still compare Ruby and Crystal stdout, and remaining `T000` markers plus shim
divergences should be listed in `notes.md`.

## Collection typing guidance

Most Ruby arrays and hashes are heterogeneous. The default translation should
keep them as Crystal `Array(union)` / `Hash(key_union, value_union)` and add
runtime-checked coercion at boundaries where Crystal's generic invariance makes
a cast impossible (`Railcar.__to_array` and `Railcar.__to_hash` are the runtime
helpers; they recurse into nested containers). Mixed unions that also contain
scalars keep the normal union cast path instead of container coercion.

When a hash is actually homogeneous and every access is by a fixed literal key
(common for options/keyword hashes), a **`NamedTuple`** is a better future
lowering than `Hash(Symbol, Union)`: Crystal then knows each key's exact type
and no value-union casts are needed. Treat that as an opt-in optimization for
proven fixed-shape hashes, not a rule for arbitrary Ruby hashes.

## Current port

`terminal-table` is the first completed end-to-end port. See
[`tools/ports/terminal-table/notes.md`](../tools/ports/terminal-table/notes.md)
and [`plans/terminal-table-gem-port.md`](../plans/terminal-table-gem-port.md)
for its shims, remaining markers, and follow-up work.
