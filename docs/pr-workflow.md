# PR workflow

## Definition of done

A change is complete when all of the following hold. Anything less is a work in
progress.

1. **The translation is verified against Ruby.** Either a conformance case
   covers it, or you ran the same program under `ruby` and under the compiled
   output and compared.
2. **`make test` is green.**
3. **`make conformance` has not regressed.** It does not have to improve, but no
   case may move backwards.
4. **Anything not translated is marked.** No new silent degradation: if the
   translator drops a construct, it emits a marker with a code, location,
   reason, and what it emitted instead.
5. **New behaviour is documented** in the commit message, and in
   [`coding-guidelines.md`](coding-guidelines.md) if it is a rule future work
   must follow.
6. **The corpus measurement is reported** when the change affects translation
   breadth (`make census`, and `make report` for driver gems).

## Commits

One change per commit. Start with an imperative subject line naming the
behaviour, not the file:

```
Translate module, constants, and/or, unless, return, ranges

Corpus markers roughly halve: builder 83 -> 41, terminal-table 134 -> 79.

Two findings from running it against builder, both more important than
the constructs above:

1. Method signatures are silently wrong. translate_def_params derives
   parameters from DefNode#locals, so every local variable in a method body
   became a required parameter -- and reported "fully translated", because no
   untranslated node is ever visited.

make test: 325 examples, 0 failures.
```

The body should carry: what changed, **what was discovered**, any intentional
divergence from Ruby or idiomatic-Crystal tradeoff, and the gate results. A
future session resumes from the commit message when it has nothing else.

## Reviewing a change

Ask, in order:

1. Is the output idiomatic, best-practice Crystal where Crystal allows it?
2. Does it ever abort on valid Ruby?
3. Does it ever produce compiling code that is silently wrong?
4. Is every approximation or intentional divergence marked, with a reason a
   reader can act on?
5. For behavior we intend to keep compatible, was it verified against Ruby —
   and for other behavior, is the Crystal choice clear and documented?

Idiomatic Crystal is the goal; a marker is a debt with an address, and a silent
miscompile is a debt with none. Compatibility shims are a last resort for a
documented porting gap, not the default way to preserve Ruby semantics.

## Keeping the repo healthy

- `crystal tool format src spec` and `ameba src spec` before committing.
- Scratch data belongs in `./temp` (gitignored), never in the tree.
- If a generated file is committed, say why in the commit message.
