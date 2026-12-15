# Plan: terminal-table gem port and reusable gem workflow

Status: terminal-table milestone complete; follow-up gaps listed below

Goal: a fresh `terminal-table` v4.1.0 checkout goes through
transpile → compile → run → stdout match against Ruby, using reusable Railcar
support and a repeatable gem-port workflow — not ad hoc `/tmp` hacks.

## Guiding decisions

- **Heterogeneous Ruby collections are the default.** `Array` and `Hash`
  observations should merge element/key/value types into one Crystal
  `Array(T)` / `Hash(K, V)` where possible, with runtime-checked coercion at
  boundaries when Crystal's container invariance blocks casts.
- **Homogeneous, fixed-shape hashes can become `NamedTuple` later.** Where a
  hash literal's keys and value types are statically known and every access is
  by a literal key (`options.fetch(:x, ...)`, `options[:x]`), a `NamedTuple`
  may be a better lowering than `Hash(Symbol, Union)`. Keep this as a targeted
  future optimization; do not force heterogeneous option hashes into it.
- **Never silently miscompile.** New lowerings must be verified against Ruby.
  Hand ports live in versioned shim files and are documented.
- **Observations are evidence, not contracts.** Use runtime observations from
  the gem's own specs, keep annotations/shims per gem, and rerun the driver
  against Ruby.

## Current milestone

The terminal-table driver produces matching stdout under both Ruby and Crystal:

```
+------+-----+
| Name | Age |
+------+-----+
| Ada  | 36  |
+------+-----+
```

This runs from versioned artifacts via `make verify GEM=terminal-table`; no
`/tmp` files or manual combined source are needed.

## Work items

### 1. Finish and verify the terminal-table port (in progress)

- [x] Fresh terminal-table v4.1.0 source under `corpus/terminal-table-git`
- [x] Spec-derived observations via `tools/observe.rb`
- [x] Driver output matches Ruby in experiment
- [x] Move annotations to `tools/ports/terminal-table/annotations.json`
- [x] Move post-translation shims to `tools/ports/terminal-table/shims.cr`
- [x] Move driver and spec observation entry point to `tools/ports/terminal-table/`
- [x] Document every shim/limitation (`Unicode::DisplayWidth`, `Style#on_change`,
      `Border` base stubs, `UnicodeBorder#horizontal` symbol cases,
      `recalc_column_widths`, etc.)
- [x] Verify from a clean `build/corpus/terminal-table` without `/tmp`

### 2. Make the gem workflow repeatable in `tools/corpus.rb`

- [x] Strip only real `require` statements in project emission (a method call
      named `require_column_widths_recalc` was being deleted with its block)
- [x] Cross-file keyword definitions (`--keyword-defs` and project scan)
- [x] Add combined-source translation for gem driver workflow
      (`build/corpus/<gem>/combined.rb`), preserving dependency order
- [x] Add `verify <gem>` command:
  - fetch if needed
  - run spec observations with `tools/observe.rb`
  - load versioned annotations and post-shims
  - transpile + compile
  - run Crystal driver and Ruby driver
  - diff stdout, report markers, exit nonzero on mismatch
- [x] Fix `report` to honor a gem-name argument instead of always looping all
      driver gems
- [x] Skip macOS AppleDouble `._*.rb` files in project/combined scans
- [x] Keep `run` useful (compile status) and make `verify` the acceptance gate

### 3. General translator/runtime fixes discovered

Implemented and covered by specs:

- [x] Optional captured block overloads
- [x] Static `send`/`const_get` lowering; string-pattern suffix filtering for
      setter dispatch
- [x] Cross-file keyword defs
- [x] Splat `super` keeps a hidden Tuple parameter
- [x] `to_s` alias adds a `to_s(io : IO)` overload
- [x] Block-pass binary operator symbols emit two-arg blocks
      (`reduce(0, &:+)` no longer compiles to unary `&.+`, which returned 0)
- [x] NilStripping: annotated nullable ivars inherited by subclasses;
      delegate target `not_nil!`; skip nil-safe calls (`nil?`,
      `responds_to?`, `==`, `to_s`, ...)
- [x] Observation typing: keep `Nil`; merge observed Array shapes into one
      `Array(element_union)`
- [x] ArgumentCasts: class-local signatures for `self`, core-method guard,
      alias receiver guard, array literal `of`, runtime `__to_array`
- [x] EmptyCollectionTypes: respect ivar TypeDeclarations, widen non-empty
      array literals from append evidence, include If/Unless branch literals
- [x] IndexAccess: auto-generate forwarding `[]?` for user classes defining
      `[]`
- [x] IvarAssignmentCasts: cast annotated ivar assignments when RHS union is
      wider
- [x] RubyMethods: UUID/`encode`-to-`scrub`, guard `lines` rename when program
      defines `lines`
- [x] `Forwardable`/`ClassIvars` delegate ivar fix
- [x] Add/refresh specs for all of the above
- [ ] Run `make lint`, `make test`, `make conformance` and fix regressions (lint/test green; conformance at baseline 21/29, no regression)

### 4. Known gaps / next candidates (not required for terminal-table driver)

- [x] `Hash` boundary coercion counterpart to `Railcar.__to_array`
      (`Railcar.__to_hash`), including recursive nested-container coercion,
      HashLiteral handling, annotated ivar Hash assignments, and mixed-union
      guard so scalar union members are not coerced as hashes
- [ ] Evaluate `NamedTuple` lowering for statically known option hashes
      (deferred: heterogeneous Hash(K,V) coercion landed first; revisit when a
      fixed-shape option-hash lowering is needed)
- [x] Dynamic symbols: runtime `to_sym`/`intern` and non-constant interpolated
      symbols lower to `Railcar.__to_sym`, a case lookup over the program's
      symbol literals; unknown runtime values raise ArgumentError instead of
      silently being Strings. Added conformance case `300_dynamic_symbols.rb`.
- [ ] Base-class method stubs / abstract dispatch for Ruby subclass-only
      methods referenced through base type
- [ ] Index result nilability: avoid breaking chains like `array[range].map`
      (currently worked around in shims)
- [ ] Runtime metaprogramming hand-port registry (`Style#on_change`,
      `instance_eval`, `instance_variable_get`, etc.)

### 5. Documentation and skill

- [x] Add gem-port workflow doc under `docs/` (fresh fetch → driver/spec
      observations → annotations → shims → verify → markers)
- [ ] Add/update skill instructions for porting a Ruby gem with Railcar (docs are the source of truth; optional external skill can point at docs/gem-porting.md)
- [x] Reference `plans/terminal-table-gem-port.md` from docs if useful

## Acceptance checklist

- [x] `ruby tools/corpus.rb verify terminal-table` succeeds and matches Ruby
- [x] Versioned per-gem artifacts are the only inputs besides `corpus/`
- [x] `make lint` passes
- [x] `make test` passes
- [x] `make conformance` does not regress (21/29 baseline)
- [x] Markers for terminal-table are documented (no hidden approximations)
- [x] Commit changes with behavior-focused message and discoveries

## Progress log

- 2026-12-15: terminal-table driver compiles and matches Ruby stdout via
  `make verify GEM=terminal-table` (5 lines exact). Versioned artifacts,
  combined-project verify command, docs, and specs are in place. Landed as
  `fc23de3` (translator/runtime support, 492 specs, conformance baseline 21/29)
  and `b124a8a` (gem-port workflow + terminal-table port).
- 2026-12-15 (follow-up): added runtime Hash coercion (`__to_hash` with
  recursive `__coerce`), annotated-ivar Hash assignment coercion, a mixed-union
  guard, and finite-symbol runtime `to_sym`/interpolated-symbol lowering.
  Gates: make lint; make test 499 examples; conformance 22/30 (up from 21/29,
  added 300_dynamic_symbols); make verify GEM=terminal-table still matches.
  Next candidates: NamedTuple lowering for fixed-shape option hashes,
  base-class method stubs, nilable index chain handling.
