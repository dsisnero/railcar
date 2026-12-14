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

## 5. Before committing

See the definition of done in [`pr-workflow.md`](pr-workflow.md).
