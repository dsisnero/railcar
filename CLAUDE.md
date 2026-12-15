# Railcar

> **How to resume:** read [`docs/development.md`](docs/development.md) for what
> this is and where it is going, then run `make lint`, `make test` and
> `make conformance`. Full checklist: [`docs/resuming.md`](docs/resuming.md).

A Ruby → Crystal transpiler, forked from
[rubys/railcar](https://github.com/rubys/railcar). Upstream converts a Rails app
into one of six languages; this fork has one target — Crystal — and a larger
goal: **any Ruby**, not just Rails. Distributed as a Crystal shard.

The objective is **not** to preserve Ruby semantics or emulate a Ruby runtime.
It is to transpile Ruby into **idiomatic, best-practice Crystal as much as
possible**: typed data structures, modules, structs/classes, properties,
immutable strings/builders, Crystal standard-library APIs, and explicit static
types. Ruby is the source language and a behavioral reference only for
compatibility that is deliberately kept. When Ruby behavior conflicts with
Crystal best practice, emit idiomatic Crystal, document the intentional
divergence, and add a compatibility shim only when a real port needs it.

## Commands

```bash
make              # build build/railcar and build/railcar-ast
make format       # crystal tool format src spec
make lint         # ameba src spec
make test         # Crystal spec suite
make conformance  # Ruby -> Crystal conformance suite
make report       # per-gem driver status (what each needs next)
make census       # marker counts per corpus gem
make verify GEM=terminal-table  # execute a versioned gem port vs Ruby
make clean        # remove build/ and ./temp/*
```

Every command above exists and is expected to pass before a change is
committed.

## Docs

- [Resuming work](docs/resuming.md)
- [Architecture](docs/architecture.md)
- [Development](docs/development.md)
- [Coding Guidelines](docs/coding-guidelines.md)
- [Testing](docs/testing.md)
- [Gem Porting](docs/gem-porting.md)
- [PR Workflow](docs/pr-workflow.md)
- [Conformance suite](conformance/README.md)

## Principles

1. **Idiomatic Crystal first.** Ruby is input, not the target mental model.
   Prefer native Crystal types, modules, structs/classes, enums, properties,
   typed collections, immutable strings/builders, and stdlib APIs over
   Ruby-style dynamic behavior. Rename/lower first, shim only for a documented
   porting gap.
2. **Never abort on valid Ruby.** Emit the best Crystal approximation and mark
   it.
3. **Never be silently wrong.** A marker costs a reader ten seconds; a silent
   miscompile costs a day. Mark both approximations and intentional divergence
   from Ruby behavior.
4. **Intentional divergence over Ruby emulation.** Do not grow shims to mimic
   Ruby quirks, runtime metaprogramming, or dynamic semantics when a clean
   Crystal design exists. If compatibility is required by a real gem port,
   prefer a general lowering or idiomatic Crystal abstraction, and record the
   boundary in the port notes.
5. **Evidence beats guessing.** The code, runtime observations, then the
   compiler — a guess only with a marker.
6. **Verify compatibility where it is intended.** Use Ruby as the oracle for
   versioned gem ports and for behavior we deliberately keep; don't assume Ruby
   semantics must win over Crystal best practices everywhere else.
7. One completed behaviour per commit.

## Session continuity (read this first)

1. Read [`docs/development.md`](docs/development.md) for what this is, how it
   ships, and why it is hard; then skim `git log --oneline -10` and `git status`.
2. Run `make lint`, `make test`, `make conformance`. Anything red should be
   explained by the last commit message.
3. Pick the next item from the measurements, not from memory: `make conformance`
   failure stage, or `make report`'s per-gem blocker.
4. Read [`docs/coding-guidelines.md`](docs/coding-guidelines.md) before changing
   a filter — most of it is a list of bugs that already happened once.
5. Start from the current snapshot and ordered next steps in
   [`docs/resuming.md#whats-next`](docs/resuming.md#whats-next). The Liquid port
   status and shim debt live in
   [`tools/ports/liquid/notes.md`](tools/ports/liquid/notes.md).

## Commit message

Imperative subject naming the behaviour, then a body that carries what changed,
**what was discovered**, any intentional divergence from Ruby or idiomatic
Crystal tradeoff, and the gate results. A future session resumes from the message
when it has nothing else. See [`docs/pr-workflow.md`](docs/pr-workflow.md).

## Definition of done

A change is complete when the emitted Crystal compiles and is as idiomatic as the
Ruby input permits, `make test` and `make lint` are green, `make conformance` has
not regressed, every untranslated construct or intentional semantic divergence is
marked with a reason, versioned ports pass `make verify` where behavior is meant
to match, and the commit message records what was found — not only what was
changed. See [`docs/pr-workflow.md`](docs/pr-workflow.md).
