# Railcar

> **How to resume:** read [`docs/development.md`](docs/development.md) for what
> this is and where it is going, then run `make lint`, `make test` and
> `make conformance`. Full checklist: [`docs/resuming.md`](docs/resuming.md).

A Ruby → Crystal transpiler, forked from
[rubys/railcar](https://github.com/rubys/railcar). Upstream converts a Rails app
into one of six languages; this fork has one target — Crystal — and a larger
goal: **any Ruby**, not just Rails. Distributed as a Crystal shard.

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

1. **Never abort on valid Ruby.** Emit the best approximation and mark it.
2. **Never be silently wrong.** A marker costs a reader ten seconds; a silent
   miscompile costs a day.
3. **Evidence beats guessing.** The code, runtime observations, then the
   compiler — a guess only with a marker.
4. **Verify against Ruby, not just the compiler.** Compiling is not behaving.
5. **Prefer idiomatic Crystal** where Crystal allows it: rename first, shim
   second, marker last.
6. One completed behaviour per commit.

## Session continuity (read this first)

1. Read [`docs/development.md`](docs/development.md) for what this is, how it
   ships, and why it is hard; then skim `git log --oneline -10` and `git status`.
2. Run `make lint`, `make test`, `make conformance`. Anything red should be
   explained by the last commit message.
3. Pick the next item from the measurements, not from memory: `make conformance`
   failure stage, or `make report`'s per-gem blocker.
4. Read [`docs/coding-guidelines.md`](docs/coding-guidelines.md) before changing
   a filter — most of it is a list of bugs that already happened once.

## Commit message

Imperative subject naming the behaviour, then a body that carries what changed,
**what was discovered**, any divergence from Ruby, and the gate results. A future
session resumes from the message when it has nothing else. See
[`docs/pr-workflow.md`](docs/pr-workflow.md).

## Definition of done

A change is complete when the translation is verified against Ruby, `make test`
is green, `make conformance` has not regressed, every untranslated construct is
marked with a reason, and the commit message records what was found — not only
what was changed. See [`docs/pr-workflow.md`](docs/pr-workflow.md).
