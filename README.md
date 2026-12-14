# Railcar

> **How to resume:** read [`docs/development.md`](docs/development.md) for what
> this is and where it is going, then run `make lint`, `make test` and
> `make conformance`. Full checklist: [`docs/resuming.md`](docs/resuming.md).

A Ruby → Crystal transpiler. Forked from
[rubys/railcar](https://github.com/rubys/railcar), which converts a Rails app
into one of six languages; this fork has one target — Crystal — and a larger
goal: **any Ruby**, not just Rails.

Distributed as a Crystal shard, for Crystal developers porting Ruby code into
their language.

**Status: early.** The Rails path works end to end and several Ruby gems now
compile; general Ruby does not work yet. What is not translated is marked in the
output rather than silently dropped — see
[`docs/coding-guidelines.md`](docs/coding-guidelines.md).

## Quick start

```bash
make                                             # build build/railcar
build/railcar --emit path/to/file.rb             # one file to stdout
build/railcar --project lib out/src              # a directory tree
make test                                        # Crystal specs
make conformance                                 # Ruby -> Crystal, graded
```

## Docs

- [Resuming work](docs/resuming.md) — start here in a new session
- [Architecture](docs/architecture.md) — pipeline, IR, filters, why it is shaped this way
- [Development](docs/development.md) — build, debugging, distribution, direction
- [Coding guidelines](docs/coding-guidelines.md) — the rules that keep it honest
- [Testing](docs/testing.md) — the three measurements and when to use each
- [PR workflow](docs/pr-workflow.md) — definition of done, commit conventions
- [Conformance suite](conformance/README.md) — the Ruby-is-the-oracle harness

## License

MIT
