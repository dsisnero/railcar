# Borrowable ideas from Roundhouse

[Roundhouse](https://github.com/roundhouse-rb/roundhouse) is the successor to
Railcar (same lineage: Ruby2js → Juntos → Railcar → Roundhouse). A reference
checkout lives at `vendor/roundhouse` (gitignored); the notes below are from
`main` at commit `5119621cf5b744bcc8962cbd03541a2ef4870eb6`. How these ideas
are sequenced into Railcar's work is in [`plan.md`](plan.md).

Roundhouse is Rails-first and multi-target, so most of its Rails lowering is
out of scope here. Its compiler architecture and verification discipline have
several things worth stealing for any-Ruby → Crystal.

## 1. Typed IR with a whole-program fixpoint

Roundhouse does not guess types at leaf syntax alone. `src/analyze/mod.rs`
runs a bounded fixpoint: type method bodies, harvest return types into the
dispatch registry, unify parameter types across call sites, rebuild the
parameter table each round, and repeat until the signature fingerprint stops
changing. `src/analyze/body/` is the body typer; `src/ty.rs` defines the type
domain.

Three design details map directly onto Railcar's current inference gaps:

- **Separate inference outcomes.** `Ty::Var` is an unknown/inference gap,
  `Ty::Untyped` is an explicit gradual escape, and `Ty::Bottom` is a divergent
  expression (`raise`/`return`) filtered out of unions. Railcar currently
  collapses these into `Railcar::Any` or leaves a bare Crystal type error.
- **Bound recursive types.** `src/analyze/fixpoint_bound.rs` caps carried
  types at 16 container levels / 512 nodes and cuts past the bound to gradual
  untyped, so recursive methods cannot grow types forever. This is the
  missing piece for making Railcar's `ParameterTypes` / `Types.infer` iterate.
- **Rebuild, do not accumulate.** The call-site parameter table is derived
  fresh from the last pass; carrying an early `Untyped` observation forward
  fuses it into the converged answer.

`BETS.md` explicitly names type inference as the reason Roundhouse replaced
Railcar's Crystal `Semantic` substrate. Even a smaller version — harvest return
types and unify parameters to a fixed point — would extend `src/filters/
types.cr` and `ParameterTypes` beyond one-pass literal inference.

## 2. Pass order as an enforced dependency table

`src/lower/mod.rs` has a single `POST_ANALYZE_PASS_ORDER` table of
`(pass_name, &[prerequisites])`. A test proves the ordering is a valid
topological order, and debug builds record the executed passes and assert they
match the table exactly. Comments about ordering cannot drift from the code.

Railcar's `transpile` in `src/cli.cr` is a long chain whose ordering is
currently explained in comments (`StructNew` before `KeywordArguments`,
`AttributeReads` before `StringAppend`, `ConditionalArguments` last). Moving
that chain to a pass list with declared dependencies and a spec that checks
them would prevent the exact class of silent regressions those comments warn
about.

## 3. Runtime written once in Ruby, with RBS sidecars

Roundhouse splits its runtime into:

- `runtime/ruby/` — Rails behavior written once in typed Ruby, transpiled to
  every target, with a `.rbs` sidecar per file declaring the public typed
  surface and `runtime/ruby/test/` running the same suite per target.
- `runtime/<target>/` — small hand-written primitives (HTTP/DB/cable/test
  glue) that are genuinely target-idiomatic.

This is a concrete shape for Railcar's roadmap item 6 ("write Rails semantics
once, transpile per target"). Railcar's `src/generator/shims.cr` currently
holds Crystal source strings for Ruby API behavior. Moving those to Ruby
sources with RBS sidecars (Railcar already has `tools/type_hints.rb` to read
RBS/Sorbet/Tapioca) would give one audited implementation, a typed public
seam, and a place to hang tests. The loader/RBS pairing lives in
`src/runtime_src.rs` and `src/rbs.rs`.

## 4. Support claims must be pinned by execution

Roundhouse's Invariant 6 (`AGENTS.md`): removing an unsupported *error* is a
claim that the emitted program runs. It must be pinned by `tests/emit_and_run.rs`
(an overlay on a real fixture asserting both zero errors and correct execution
under the emitted target), not only by a diagnostic-count test.

`docs/pipeline/verification.md` separates evidence layers: ingest/analysis,
compile/toolchain, framework tests, live DOM/JSON comparison, and browser/e2e.
Railcar's conformance oracle already enforces runtime behavior; the borrowable
habit is making marker removal fail without a corresponding case/test run, and
keeping "compiles" strictly weaker than "matches Ruby" in every claim.

Roundhouse's diagnostic pipeline (`src/diagnostic.rs`, `src/analyze/
attribution.rs`) also gives every unsupported gap a structured kind, severity,
span and message, with separate **error** (unsupported), **warning** (modeling
debt) and **info** (root-cause attribution) levels. Railcar markers carry code,
location and reason; adding a severity/coverage summary could make `--stats`
sort work by kind instead of only count.

## 5. Crystal emitter techniques

`src/emit/crystal/expr.rs` and `src/emit/crystal/ty.rs` contain concrete
Crystal-specific patterns beyond Railcar's current passes:

- **Expected-type propagation into empty literals**: `[] of T` / `{} of K => V`
  come from the inferred expected type rather than a later collection pass.
- **Typed `.not_nil!` bridging**: the body typer records narrowed ivar/reader
  types; emission inserts `.not_nil!` at the narrowed reads and suppresses it
  in special methods (e.g. `[]` readers on fresh records). Railcar's
  `NilStripping` does a similar rewrite syntactically and marks it; using
  inferred types would narrow the markers.
- **Checked downcasts**: `.as?(T).not_nil!` for runtime-checked union
  narrowing, versus Railcar's `.as(T)` argument casts.
- **`String::Builder` for append accumulators**: Railcar's `StringAppend`
  rewrites `x = x + s` (O(n²), marks aliasing); Roundhouse recognizes the
  accumulator triple at the IR hint level and emits a builder where the
  temporary does not escape.
- **Small runtime seams**: `runtime/crystal/core_errors.cr` defines
  `NoMethodError`/`NameError` as direct `Exception` subclasses so rescues do
  not catch everything; `runtime/crystal/param_value.cr` shows a recursive
  type alias built through generic `Hash`/`Array` constructors.

## 6. Lowering recipes relevant to current conformance gaps

A few small lowerers in `src/lower/` solve shapes Railcar still trips on:

- `each_with_index.rs`: flattens `each.with_index` into `each_with_index`,
  preserving a non-zero offset by renaming the block parameter and binding a
  local. Related to Railcar's `each_with_index.map` producing a lazy Crystal
  iterator instead of an Array (`030_arrays`).
- `range_enumerable.rs`: routes Enumerable calls on integer ranges through
  `to_a`, where the target already has the method (`120_ranges` family).
- `literal_append.rs`: rewrites `"literal" << x` to `+` only when the
  argument is a String (Ruby `String#<<` with an Integer appends a codepoint);
  same boundary Railcar's `StringAppend` enforces.
- `enumerable_ext.rs`: grounds ActiveSupport/reopened-builtin helpers as
  module functions taking the receiver as an argument (evaluated once), which
  is a good pattern for Railcar's shims instead of reopening Crystal builtins
  when behavior differs.
- `emit/shared/utf8_chr.rs` and `string_bytes.rs`: whole-call primitive hooks
  at the top of expression emission, avoiding ad-hoc handling in every node.

## What not to copy

- Roundhouse is Rails-specialized; its schema/association/Arel/model lowering
  is not the layer Railcar is building.
- Its strict targets *refuse* unsupported constructs (errors), while Railcar
  intentionally never aborts on valid Ruby and marks approximations. The
  evidence discipline is worth borrowing; the refusal policy is a different
  product decision.
- Roundhouse's `Ty::Untyped` renders as `String` in Crystal (a fallback for
  their closed subset). Railcar's mapped-union `Railcar::Any` fallback is more
  honest for arbitrary Ruby and should not be replaced by that choice.
