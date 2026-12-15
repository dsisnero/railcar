# Coding guidelines

The rules below are not style preferences. Each one exists because breaking it
produced a bug that took time to find — most of them during the session that
ported four Ruby gems.

## The central rule: never abort, never lie

A Ruby → Crystal transpiler meets two kinds of Ruby: what it can express, and
what it cannot. There are exactly three acceptable responses, in order of
preference:

1. **Rename** — Crystal spells it differently. Output stays idiomatic.
   `inject` → `reduce`, `key?` → `has_key?`.
2. **Shim** — Crystal lacks the behaviour. Emit a small implementation.
   `Array#pack("U*")`, `Object#then`.
3. **Marker** — Crystal genuinely cannot express it. Emit the best
   approximation and a comment saying what was lost.
   `send`, `eval`, dynamic `define_method`.

What is *not* acceptable is stopping the build, or emitting something that
compiles but is silently wrong. A marker costs a reader ten seconds; a silent
miscompile costs them a day.

```crystal
# TODO(railcar T025 CaseNode) app/x.rb:12:3 -- case/when has no Crystal
#   equivalent yet; branches were emitted as sequential expressions, so EVERY
#   branch may execute
```

A marker must carry: a stable code (derived from the Prism node type id), the
source location, *why* it failed, and *what was emitted instead*. A marker that
says only "unsupported" cannot be acted on.

## Evidence beats guessing

When a type must be invented, use the strongest available source, in order:

1. **The code** — a literal, a default value, a visible receiver type.
2. **Runtime observations** (`tools/observe.rb`) — what callers actually passed.
3. **The compiler** (`tools/corpus.rb annotate`) — what Crystal says it needs.
4. **A guess** — only with a marker, and only as a last resort.

`Railcar::Any` is a guess. It is a union of scalars, so it cannot hold a
container; using it for an instance variable manufactures a type error two steps
later that is harder to read than the original. Prefer leaving a declaration
unannotated — Crystal infers from the body and callers — over annotating it
with `Any`.

## Idiomatic Crystal first; verify compatibility where intended

The target is clean, best-practice Crystal, not a Ruby runtime emulator. Prefer
native Crystal types, modules, structs/classes, properties, immutable strings or
`String::Builder`, typed collections, and standard-library APIs. Do not preserve
Ruby dynamic behavior at the cost of worse Crystal when a direct idiom exists;
mark any intentional divergence instead.

When compatibility is the goal — versioned gem ports, conformance cases for
behavior we intend to keep, and one-off fixes to those behaviors — run the same
program under `ruby` and the compiled Crystal output. The conformance suite does
this automatically. Do not treat a Ruby-matching shim as the default solution:
fix the general lowering when possible, and document a port shim when not.

## Filters

- **Order matters.** Filters that *generate* code (e.g. `Forwardable` emitting
  `delegate ... to:`) must run after filters that *rewrite* it
  (`KeywordArguments`), or their output gets rewritten as if it were input.
- **A filter that inserts statements runs last**, because Crystal's
  `transform(Expressions)` collapses a single-expression `Expressions` back to
  the expression, undoing wrappers added earlier.
- **Never return early on `as?(Expressions)`.** A body holding one statement
  arrives unwrapped. Both shapes must be handled.
- **Test that the filter runs.** Two filters in this repo silently did nothing
  for a while: one returned early on every input, another was inserted outside
  the method it was meant to extend. A `STDERR.puts` under an env var is an
  acceptable debugging aid; leaving it in is not.

## Crystal AST pitfalls

Learned the hard way, all verified against the compiler:

- `Crystal::Var("")` is how a destructured block parameter is represented. It
  cannot be reconstructed — name the pair and destructure inside the body.
- A `Paren` wrapper is **not durable**: any pass that rebuilds the expression
  list drops it. Use a temporary variable instead.
- The printer forces parentheses whenever a call has arguments
  (`to_s.cr`: `has_parentheses? || !args.empty?`), so `puts(x)` cannot be made
  to print as `puts x` without a custom printer.
- `def f; yield; end` formats to `def f(&)`, which makes the block **required**.
- A method containing `yield` cannot be called without a block at all, even
  under `block_given?`.
- Setters take exactly one parameter, so a stub for `x=` cannot use a splat.
- `Crystal::Alias` is for *type* aliases only; method aliases become forwarding
  defs.
- Built-in value types (`Nil`, `Int32`, …) are structs and are reopened with
  `struct`, not `class`.

## Signatures and names

- Tables keyed by method name alone are wrong across classes: every class has
  its own `initialize`. Qualify by class when the answer depends on it.
- A rename is safe only when the name means the same thing everywhere. `count`
  → `size` broke a user-defined `Registry.count`; restrict renames by receiver
  where possible.
- "Undefined method" in a compiler error sometimes means *renamed*, not
  missing. Check Crystal's name before building a shim.

## Code style

Standard Crystal: `crystal tool format`, then `ameba`. Comments explain *why*
a decision was made, not what the line does — the "why" is what a future reader
cannot recover from the code.
