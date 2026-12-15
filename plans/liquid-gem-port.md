# Plan: liquid gem port

Status: compiles / driver matches; idiomatic-Crystal cleanup remains

Goal: run Liquid v5.14.1 through the same versioned gem-port workflow as
terminal-table: transpile → compile → run → stdout match against Ruby, while
using it to stress-test template parsing, context hashes, filters, dynamic
dispatch, and container typing. The long-term objective is idiomatic Crystal,
not a Ruby-runtime emulator; hand-port shims here are tracked debt.

## Inputs / artifacts

- Corpus source: `corpus/liquid-git` (pinned v5.14.1, gitignored)
- Port directory: `tools/ports/liquid/`
  - `port.json`
  - `driver.rb`
  - `spec_driver.rb` (or equivalent observation entry point)
  - `annotations.json` (once compiler/observations require it)
  - `shims.cr` (only documented hand ports)
  - `notes.md`

## Work items

- [x] Add `liquid` 5.14.1 as a driver gem in `tools/corpus.rb` with a
      deterministic Ruby/Crystal driver
- [x] Fetch fresh source into `corpus/liquid-git`
- [x] Inspect Liquid's dependencies and test suite; build a spec observation
      driver for `tools/observe.rb`
- [x] Run observations, combined translation, and compile loop
- [x] Add/minimal annotations and versioned shims as evidence requires
- [x] Fix general translator/runtime gaps surfaced by Liquid (not gem hacks)
- [x] `make verify GEM=liquid` matches Ruby stdout
- [x] Document remaining markers and shim divergences in
      `tools/ports/liquid/notes.md`
- [x] Refresh docs/testing or gem-porting notes if the workflow changes
- [x] Run full gates: make lint, make test, make conformance, verify both ports
      (conformance remains at its known 22/30 baseline; no regression)

## Next work after reset

- [ ] Replace Liquid's remaining runtime casts/`Railcar::Any` with idiomatic
      typed Crystal where shapes are recoverable (see `notes.md` marker list)
- [ ] Lower string accumulation (`<<`/output) toward `String::Builder` or a
      Crystal buffer abstraction instead of reassignment + manual return plumbing
- [ ] Expand `driver.rb`/`spec_driver.rb` to cover Liquid filters, tags, and
      rendering, and wire full filter dispatch in `StrainerTemplate#invoke`
- [ ] Remove Liquid shims as general lowerings land; prefer idiomatic Crystal
      over preserving Ruby quirks, documenting intentional divergence

## Progress log

- 2026-12-15: created plan; network works; pinned Shopify/liquid v5.14.1
  (latest RubyGems release queried was 5.14.1).
- 2026-12-15: Liquid v5.14.1 now compiles and `make verify GEM=liquid`
  reports COMPILES / driver MATCH (`Hello ADA!`). Porting surfaced general
  translator/runtime gaps: lambda parameter/local confusion, bare `raise`,
  explicit `super()`, regex scan captures, observer sibling-class
  normalization, default-argument container coercion, immutable-string
  propagation, and custom setter preservation. Documented shims and remaining
  markers in `tools/ports/liquid/notes.md`.
