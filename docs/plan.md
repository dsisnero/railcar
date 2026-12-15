# Plan

This is Railcar's working plan: architecture and sequencing, not a status page.
Current measurements stay in `make conformance`, `make test` and `make report`;
the reasoning behind the Roundhouse-derived items is in
[`roundhouse-notes.md`](roundhouse-notes.md). Roundhouse itself is checked out
at `vendor/roundhouse` (commit `5119621cf5b744bcc8962cbd03541a2ef4870eb6`).

The non-negotiables stay what [`coding-guidelines.md`](coding-guidelines.md)
says: never abort on valid Ruby, never silently miscompile, verify against Ruby,
and mark every approximation with code, location, reason and what was emitted.
Borrowed ideas are chosen to make those rules cheaper to keep, not to replace
them with Roundhouse's abort-on-unsupported policy.

## Current baseline (December 2026)

- `make conformance`: 18/29 cases (all remaining failures are COMPILE; no
  RUN/MATCH failures). 030_arrays and 060_loops recent passes came from the
  Array protocol and catch/throw workstreams.
- `make test`: 454 examples, 0 failures.
- Landed so far: Workstream 0 (pass manifest), Workstream 1a/1b (outcome model
  and bounded signature fixpoint), part of 1c (restrictions feeding empty
  collections, cast skipping), 4a (stdout oracle, JSON/baseline conformance),
  and Workstream 2a/2b pieces (Array zip/puts/partition/map, catch/throw).
- Driver gems: `builder`, `terminal-table`, `mustache` and `kramdown` are
  still blocked on inference or Crystal-type shape issues; the blockers are
  printed by `make report`.

Order work by what removes a blocker or a family of conformance failures, not
by how many unrelated constructs one patch happens to touch.

## Workstream 0: Make the pass pipeline explicit

Roundhouse keeps pass ordering in one table with declared prerequisites instead
of in comments. Railcar's `transpile` in `src/cli.cr` has ordering comments that
have already encoded real bugs (`StructNew` before `KeywordArguments`,
`AttributeReads` before `StringAppend`, `ConditionalArguments` last).

### Steps

1. Extract the filter chain into a small manifest, e.g.
   `src/pipeline.cr`, with one entry per pass:
   `{name, requires: [pass names], build: ->(context) { filter } }`.
   `build` receives the per-run context (observations, annotations, requires
   rewriter) so passes that need configuration stay explicit.
2. Keep the current order as the list order and move every ordering comment
   onto the entry's `requires` list or its rationale comment.
3. Make `transpile` iterate the manifest; keep the same behavior, including
   running observation-dependent passes only when observations are present
   (or always running them with an empty source).
4. Add `spec/pipeline_spec.cr` that checks:
   - every declared prerequisite appears before its dependent;
   - pass names are unique;
   - the manifest covers every pass `transpile` intends to run (a debug/test
     assertion, analogous to Roundhouse's executed-pass check).
5. Add a comment in `docs/development.md` telling future contributors to add a
   pass to the manifest rather than inserting a bare `ast.transform(...)`.

**Acceptance:** no generated output changes; `make test` and
`make conformance` are unchanged. Removing a prerequisite or moving a pass
breaks the spec.

## Workstream 1: Type inference as a bounded whole-program fixpoint

This is the highest-leverage borrow. Roundhouse's
`src/analyze/mod.rs` + `src/analyze/body/` + `src/analyze/fixpoint_bound.rs`
replace guessing at each leaf with a fixpoint over method bodies, call sites
and return types. Railcar currently has shallow syntactic `Types.infer`, a
one-pass call-site `ParameterTypes`, runtime observations, and a compiler
feedback loop (`--infer`). The gap is visible in `Money#+` (`160_struct`),
`100_classes`, and the corpus driver blockers.

### 1a. Separate the outcomes of inference

In `src/filters/types.cr`, introduce explicit outcomes (behind a small API so
existing `String?` callers can migrate without a flag day):

- `Known(type : String)` — a Crystal type expression proven from syntax or
  inference.
- `Unknown` — no evidence; never emit a restriction or annotation from it.
- `Bottom` — the expression does not return normally (`raise`, `return`,
  `next`/`break` escaping), so it is dropped from unions.
- Keep `Railcar::Any` only for the marked observation fallback. Inference
  must never manufacture a `Railcar::Any` annotation; an unresolved ivar or
  parameter stays unannotated so Crystal reports the real error.

Add union helpers that deduplicate, drop `Bottom`, and treat `Unknown` as
"no result" rather than a member of the union.

### 1b. Whole-program fixpoint pass

Replace the one-shot body of `src/filters/parameter_types.cr` with a pass that
runs after `ApplyObservations` / `AttributeTypes` and before
`EmptyCollectionTypes`, `ArgumentCasts` and `NilStripping` (declare these in
the Workstream 0 manifest). Keep the current call-site qualification rules:
`X.new` → `X#initialize`, `X.m` → `X.m`, `self` and bare calls resolved to the
enclosing class or unique top-level definition, overloads and splats left
alone.

Algorithm:

1. **Collect definitions and sites.** Record qualified method definitions,
   existing restrictions, defaults, restrictions from observations, and call
   sites. Resolve receiver types for `X.new`, constants, and locals whose
   current assignment is a known constructor/value; record a call site only
   when its receiver definition is unambiguous. Track `splat`, named arguments
   and unknown shapes conservatively.
2. **Seed maps.** Explicit restrictions and observations win; then default
   literal types (`Types.infer(default)`); otherwise `Unknown`. Build a fresh
   table every round — never carry an early `Unknown` into a later round.
3. **Type bodies and harvest returns.** Walk definitions with a local scope
   (parameters, assignments, block parameters, ivar types) and infer each
   expression. For every resolved call, unify argument types into the callee's
   parameter types (union, not first-wins). Harvest each method's return type
   from its body (`raise`/`return` paths contribute `Bottom`, not `Nil`).
   Store the harvested return type on the call so a chained receiver can be
   typed in the next round.
4. **Iterate to a fingerprint.** Repeat until the map of parameter and return
   signatures is unchanged, capped at a small fixed number of rounds (start
   with 8; record when the cap is hit rather than looping unbounded). Apply
   Roundhouse's bounds to every carried type: at most 16 nested container
   levels and 512 type nodes; cut deeper positions to `Unknown` and record a
   `TypeFallback` note so recursive types show up in `--stats`.
5. **Final pass.** Run one last body walk and return harvest after convergence
   so the registry is not one round behind. Annotate only missing parameter
   restrictions; never overwrite an explicit restriction or observation.
6. **Keep the visible-unit assumption honest.** Project mode translates files
   independently. A parameter inferred from calls in one file can reject a
   different call in another file at Crystal compile time; that is loud, not
   silent. Document it in the filter comment and `docs/development.md`; if a
   method has no call sites in the file, leave it unannotated.

### 1c. Feed the result into the existing passes

- `EmptyCollectionTypes` should accept expected types from the fixpoint
  (`[]` assigned to a typed parameter, returned from a typed method, or
  pushed into a typed collection) instead of maintaining a second independent
  inference table. Keep its usage-evidence pass as a fallback.
- `NilStripping` should use inferred branch/guard narrowing and definite
  assignment to insert `.not_nil!` only where Crystal needs it, especially
  after `return` early-exit guards. Keep markers where narrowing is an
  assumption.
- `ArgumentCasts` should skip inserting `.as(T)` when the inferred argument
  type already equals `T` (splitting unions/builtin generics first), so
  inferred signatures do not turn every call into a marked cast. Keep casts
  when the value is genuinely a wider union.

### Tests and acceptance

- Specs in `spec/types_spec.cr` / `spec/parameter_types_spec.cr`:
  return-type propagation through a helper, multiple call sites producing a
  union, a local receiver `m = Money.new(1); m.cents`, recursion bounded by
  depth/nodes, mutual recursion capped, `raise` branches excluded from
  unions, unknown argument staying unannotated, observations/restrictions
  preserved, overloaded/splat/named calls skipped.
- Conformance: no existing case regresses; `160_struct` and `100_classes`
  stay green; cases blocked on inferred ivars/unions (`070_exceptions`,
  `110_assignments`, `210_constants`) move past their first error. Add a
  conformance case covering recursion and mixed call-site types if none exists.
- Add a `--stats` spec asserting inference itself never introduces
  `Railcar::Any`; only the observation/empty-collection fallback may.

## Workstream 2: Close the semantic conformance gaps

These are independent of the inference rewrite and can proceed in parallel;
the inference work exposes more of them by letting cases compile further.
Fix by family, one completed behavior per commit, with Ruby-vs-Crystal
verification.

### 2a. Array and Hash protocol semantics (`030_arrays`, `040_hashes`)

- `Array#zip` must pad with `nil` and return nested Arrays, not Crystal
  tuples (a runtime helper taking the receiver once, mapped by `RubyMethods`).
- `puts` on an Array must print one element per line recursively, not
  Crystal's array inspect. Plan a lowering/helper that preserves `nil` as a
  blank line and avoids changing `print`/`p`.
- `each_with_index.map` / enumerator chains must return an Array eagerly
  (roundhouse's `each_with_index.rs` is the shape: flatten to
  `map_with_index` when the chain ends in a materializer; keep lazy iterators
  where the code actually wants an enumerator).
- `partition` returns a two-element Array in Ruby, not a Crystal Tuple;
  convert at the call boundary or in a helper.
- `Hash#sort_by` returns an Array of `[key, value]` Arrays; `transform_keys`,
  `each_with_object`, and `min_by` need Ruby-shaped results and typed empty
  hashes. Prefer module helpers over reopening Crystal builtins when behavior
  differs (roundhouse's `enumerable_ext.rs` pattern).

### 2b. Control flow and exceptions (`060_loops`, `070_exceptions`)

- Lower `catch`/`throw` to a small exception-based helper carrying
  `(tag, value)` and catching only a matching tag; guard against user-defined
  `catch`/`throw` methods the same way `sum` is guarded.
- Emit Crystal `ensure` and translate `retry` with a bounded loop/retry
  lowering; record markers where a retry cannot be represented.
- Map Ruby exception constants to Crystal's hierarchy (`ZeroDivisionError` →
  `DivisionByZeroError` already landed; audit the rest, including
  `NoMethodError`/`NameError` shims as in roundhouse's `core_errors.cr`).

### 2c. Remaining Object/String/Symbol gaps

- `200_string_advanced`: move string helpers (`swapcase`, `squeeze`, `tr`,
  `scan`, `casecmp?`, `succ`, etc.) into Workstream 3's runtime source with
  Ruby parity tests.
- `101_modules` / `170_object_methods`: `Object.new`, `extend` and reflective
  method objects are genuinely dynamic. Implement what can be modeled
  statically; for the rest emit the existing marker/stub and document it
  rather than faking a dynamic object.
- `230_pipelines` and `190_pattern_matching`: block shorthand `&.to_sym` must
  run the same `DynamicSymbol` lowering as direct `.to_sym`; runtime symbols
  remain an honest marker. Pattern matching (`case/in`, array/hash patterns)
  needs a dedicated lowering pass; don't attempt it via ad-hoc shims.

### 2d. Crystal-specific lowering

- Extend `StringAppend` with a conservative escape check: an append target
  that is only used as the accumulator and never aliased/read between appends
  can emit `String::Builder` (roundhouse's tagged `StringBuilder` rewrite);
  keep the reassignment + marker path whenever aliasing is possible.
- Use expected-type propagation from Workstream 1 for empty literals instead
  of the global `fill_remaining` guess where a concrete type is visible.

## Workstream 3: Runtime written once as Ruby + RBS sidecars

Roundhouse's two-layer runtime (`runtime/ruby/` typed Ruby + `.rbs` sidecars
and its own test suite; small hand-written `runtime/<target>/` primitives) is
the concrete shape for roadmap item 6. Railcar's counterpart today is a set of
Crystal string shims in `src/generator/shims.cr`.

### Layout

```
runtime/ruby/core/*.rb        # Ruby implementations of Ruby-core behavior
runtime/ruby/core/*.rbs       # typed public surface per file
runtime/ruby/test/*_test.rb   # executable Ruby parity examples
src/generator/runtime.cr      # loads/transpiles/injects only used helpers
```

- Runtime files expose module functions in a `Railcar::Runtime` namespace
  (taking the receiver as the first argument) so they never conflict with a
  user's own methods or reopen a Crystal builtin with different semantics.
  `RubyMethods` rewrites a Ruby call to the helper and evaluates the receiver
  exactly once.
- Each `.rb` has an `.rbs` sidecar for its public signature. Feed those
  signatures into Workstream 1's type maps (reuse `tools/type_hints.rb` or
  extract a small Crystal reader); the sidecar is also the reviewable contract.
- The loader scans the transformed AST for needed helpers, transpiles only
  those files with the normal pipeline, and injects them once. In single-file
  mode inline them; in project mode emit a shared `railcar_runtime.cr` and
  require it once instead of repeating definitions in every file.
- `tools/runtime.rb` (or a Makefile target) validates that every runtime file
  has a sidecar and test, runs the Ruby tests under `ruby`, and runs the same
  examples through the transpiled Crystal to compare stdout. Per-target
  runtime tests are part of `make test` and the conformance suite covers
  integration.

### Migration order

Move existing shims one behavior per commit: `fetch`, `sort`, `pack`, `then`,
`frozen?`, `__div`, `__lines`, then new String/Array/Hash helpers from
Workstream 2. Each move keeps generated output equivalent and leaves no
Crystal source string behind in `src/generator/shims.cr`.

**Acceptance:** shims are authored and tested as Ruby with RBS contracts;
`railcar --emit` on a program needing one still emits self-contained Crystal;
`make test` and `make conformance` never regress; generated projects do not
duplicate runtime definitions.

## Workstream 4: Verification and diagnostics discipline

### 4a. Make support claims cheap to check

- Codify Roundhouse's Invariant 6 in Railcar terms: a commit that removes a
  marker or advances a conformance stage must include a Ruby-verified case
  (existing conformance case, new case, or a spec that compiles and runs the
  emitted Crystal). Compiling alone is not the claim.
- Extend `tools/conformance.rb` with a machine-readable `--json` result and a
  baseline mode so CI/pre-commit can separate "already-failing" from
  "regressed". Keep the human table as the default.
- Fix the oracle to compare program stdout (stderr diagnostics/warnings stay
  separate). This removes the Ruby literal-condition warning from
  `050_conditionals`' expected output and makes the oracle measure behavior,
  not the host Ruby's warning text.

### 4b. Structured marker ledger

`src/generator/translation_notes.cr` already owns marker codes and reasons.
Extend `Notes` with a machine-readable summary (`railcar --emit --stats --json`
or a `--stats=json` flag) containing marker, node type, count, file/line and
whether it is an approximation or a hard limitation. Add severity metadata to
the reason table (approximation / compile-blocker / semantic-divergence). Use
that output in `tools/corpus.rb` and `make census` so work is ranked by
blocking severity and frequency, not just raw marker count.

### 4c. Testing ergonomics

- Add a completion sentinel check to generated test scripts and helper
  runners (the roundhouse `emit_and_run` pattern) so a script that exits early
  cannot pass.
- Record skipped prerequisites explicitly (`ROUNDHOUSE_SKIP_LOG` equivalent)
  when corpus/report probes lack a toolchain; a skip must not look like a
  pass.

## Workstream 5: Broader language and Rails breadth

These are the existing roadmap items; compiler foundations above unblock them
and should be landed first where they overlap.

1. **Small debt cleanup** — done; keep it that way with Workstream 0.
2. **Semantic analysis for views** — use the typed locals/ivars from
   Workstream 1, not a second view-specific heuristic. Keep generated view
   code tested through the same conformance path.
3. **Rails pattern filter breadth** — scopes, callbacks, enums, polymorphic
   associations. Each new filter gets a manifest entry, a spec and a corpus/
   conformance example; a Rails convention that maps to a known type is a
   seed for Workstream 1.
4. **Ruby language breadth** — continue MethodMap rows and Crystal AST node
   kinds; prefer a runtime helper with a Ruby parity test over a rename when
   semantics differ.
5. **Status-section infrastructure** — layout transpilation, per-request
   flash, configurable DB; keep runtime pieces in the Workstream 3 shape.
6. **Generated runtime** — Workstream 3 is the first concrete implementation
   of the shared runtime; extend it from Ruby core into Rails helpers.
7. **Framework targets** — defer until the single-target Crystal path and
   shared runtime are stable; the lowering boundary (no Rails DSL reaching
   emit) is still a good constraint to preserve.

## Sequencing and gates

Recommended order:

1. Workstream 0 (pipeline manifest) — small, protects every later change.
2. Workstream 1 (type model + bounded fixpoint) — biggest unblock, gives
   Workstream 2/3 type evidence.
3. Workstream 2a–2d in parallel with Workstream 3 migration; fix conformance
   families with parity tests as each helper lands.
4. Workstream 4a/4b alongside the first two workstreams, so new fixes are
   pinned and marker movement is measurable.
5. Remaining feature breadth.

Every merge still passes `make lint`, `make test` and `make conformance`, with
the conformance number and `make report` blocker list recorded in the commit
message. No workstream may introduce a silent approximation; unresolved cases
keep a marker with an actionable reason.
