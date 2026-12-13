# Railcar

A Ruby → Crystal transpiler.

Forked from [rubys/railcar](https://github.com/rubys/railcar), which converts a
Ruby on Rails app into a Crystal/Elixir/Go/Python/Rust/TypeScript web app. This
fork has one target and a much larger ambition: **any Ruby**, not just Rails
apps.

**Status: early.** General Ruby does not work yet. See [Where it stands](#where-it-stands).

## What it is

```
Ruby source (.rb)
    |
    v
Parse (Prism, the official Ruby parser)
    |
    v
Crystal AST (intermediate representation)
    |
    v
Lowering passes (Ruby semantics → Crystal semantics)
    |
    v
Crystal source (.cr)
```

Crystal's own AST is the IR, for two reasons: serialising it gives idiomatic
Crystal nearly for free, and Crystal's type inference engine can be run over it
to resolve Ruby's duck typing *before* emission.

## Where it stands

Two things work today:

1. **The inherited Rails path.** A Rails app (models, controllers, ERB views,
   routes, Turbo Streams) transpiles to a Crystal web app that compiles and
   passes its specs. `make test` runs 313 Crystal specs; CI generates the demo
   blog and builds it.
2. **Single-file transpilation.** `railcar --emit file.rb` translates one Ruby
   file to Crystal on stdout. This is the entry point the conformance suite uses.

General Ruby does not work yet, and it is not close. The current translator
models 31 of Prism's 151 node types. The rest are approximated rather than
refused: every untranslated construct is emitted best-effort with a
`TODO(railcar T025 CaseNode)` marker naming what it was, where, why, and what
replaced it. Partial translation plus a visible triage list is more useful than
refusing to emit anything.

## Conformance

```bash
make conformance
```

`conformance/cases/` holds self-contained Ruby programs. Ruby is the oracle:
passing means the transpiled Crystal compiles, runs, and prints exactly what
`ruby` prints. Current baseline: **1/25**.

Every case is graded at four separate stages (`TRANSPILE`, `COMPILE`, `RUN`,
`MATCH`), because "it failed" hides whether the translator, the type checker, or
the semantics is at fault. `railcar --emit --stats` additionally reports which
Prism node types the translator degraded — that table is the syntax work queue.

See [conformance/README.md](conformance/README.md).

## The hard part

Crystal is statically typed; Ruby is not. Three layers, very different costs:

1. **Syntax** — finite. ~120 node types left, each mechanical. The harness
   measures this directly.
2. **Stdlib semantics** — large but bounded. Crystal's core API overlaps Ruby's
   heavily but not exactly (`String#include?`/`includes?`). Handled by a
   table-driven method map plus a `ruby_compat` shim where a name has no Crystal
   equivalent.
3. **Dynamicity** — unbounded unless designed for. `send`, `define_method`,
   `method_missing`, `eval`, open classes, refinements.

The design is **tiered**: emit idiomatic Crystal first, run semantic analysis,
and lower only the methods that fail static analysis onto a dynamic
representation. Per-method granularity, not per-program. The type checker
decides where the boundary is.

Known outright limits, which will not be solved: `eval` of arbitrary strings,
refinements, and Ruby's threading/fiber-scheduling semantics.

## Build

Requires Crystal ≥ 1.10, Ruby (for the `prism` parser), and SQLite3 headers.

```bash
make
```

`make` builds `libprism` from the prism gem. On Rubies where prism ships as a
*default gem* there is no source tree to build from, so install a standalone
copy and point the build at it:

```bash
gem install prism --install-dir /tmp/prismgem
make PRISM_GEM=/tmp/prismgem/gems/prism-1.8.2
```

## Usage

```bash
# one file
build/railcar --emit path/to/file.rb

# a Rails app (the inherited path)
build/railcar path/to/rails/app path/to/output
cd path/to/output && shards install && crystal build src/app.cr

# RBS type signatures for a Rails app
build/railcar --rbs path/to/rails/app path/to/output
```

## Test

```bash
make test           # 313 Crystal specs
make conformance    # Ruby → Crystal conformance suite
```

## Roadmap

1. Land the conformance harness and a baseline number. *(done — 1/25)*
2. Keep translating rather than failing: every construct that can't be lowered
   yet is emitted best-effort and marked inline. *(done — see
   [conformance/README.md](conformance/README.md))* Then burn down the marker
   list from the top, starting with `RangeNode`, `LocalVariableTargetNode`,
   `CaseNode`/`WhenNode`, `BeginNode`/`RescueNode`, `ModuleNode`, `YieldNode`.
3. Build the `ruby_compat` layer for the Ruby core API that Crystal spells
   differently or lacks.
4. Add the dynamic tier for metaprogramming, in `conformance/dynamic/`.
5. Retire the Rails-specific filters. Rails becomes a library on top of plain
   Ruby support, not a special case in the pipeline.

## Relationship to upstream and ruby2js

Diverged from [rubys/railcar](https://github.com/rubys/railcar), which remains
the multi-target Rails project. Both descend from the ideas in
[ruby2js](https://www.ruby2js.com/): parse with Prism, transform an AST through
composable filters, serialise the result. The demo blog used by the Rails tests
is built by the [ruby2js CI](https://github.com/ruby2js/ruby2js/blob/master/test/blog/create-blog).

## License

MIT
