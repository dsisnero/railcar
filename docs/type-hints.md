# Type hints from RBS, Sorbet and Tapioca

Ruby code rarely carries parameter types, but real projects often already have
them in a type checker's files. `tools/type_hints.rb` collects those hints into
the two JSON feeds Railcar already understands:

- `--observations` (parameter and return types, normally produced by
  [`tools/observe.rb`](observe.rb) from running the code)
- `--annotations` (instance-variable types, normally produced by compiler
  error loops)

```bash
ruby tools/type_hints.rb --root path/to/repo \
  --observations build/hints/obs.json \
  --annotations build/hints/ann.json

build/railcar --emit lib/thing.rb \
  --observations build/hints/obs.json \
  --annotations build/hints/ann.json
```

## What it reads

| Source | File(s) | Extracted as |
|--------|---------|--------------|
| Inline RBS | `.rb` files using `#:` or `# @rbs` comments | method parameter types, return types, attribute/ivar annotations |
| RBS signatures | `.rbs` files | method parameter/return types, attributes, instance variables |
| Sorbet | `sig { params(...).returns(...) }` in `.rbi` files | parameter and return types |
| Tapioca | `sorbet/rbi/**/*.rbi` (Sorbet signatures plus YARD comments) | signatures when present, otherwise `@param` / `@return` comments |

Tapioca-generated RBI files are the common case: they carry Sorbet `sig`
blocks for gems that have typed definitions and YARD `@param` / `@return`
comments for the rest. A method often carries both forms (`# @return [Type]`
and `sig { returns(Type) }`), so duplicate types are merged rather than
repeated.

`tools/type_hints.rb` needs the `prism` gem (already required by the build) and
optionally the `rbs` gem for `.rbs` and inline-RBS parsing. Without `rbs`, the
RBI and YARD sources still work.

## Mapping rules

Ruby type names are mapped to the Crystal types Railcar emits:

- `String`, `Symbol`, `Integer -> Int32`, `Float -> Float64`, booleans and
  `nil`
- `Array(T)`, `Hash(K, V)`, `Set(T)`, tuples
- optional / nullable types become `T | Nil`; unions are merged top-level
- `untyped`, `void`, `self`, interfaces, type variables, aliases and generic
  classes whose Crystal spelling needs type arguments are dropped rather than
  guessed. An unannotated parameter is better than a wrong restriction.
- `tools/type_hints.rb` writes hint types as `{"crystal": "Array(String)"}` in
  its observation descriptors; `ObservationTypes` accepts that alongside the
  runtime descriptors from `tools/observe.rb` and records the class names in
  the erased-any union.

Positional parameters in an RBS file may be unnamed (`(String) -> bool`). In
inline RBS the Ruby `def` node supplies the parameter names, so they are
matched positionally; in a standalone `.rbs` file unnamed parameters are
skipped.

## Example: ruby-lsp

`ruby-lsp` is included in the corpus (`tools/corpus.rb`) as a census gem. It is
a good probe for this tool because it uses inline RBS comments throughout its
own source and ships a full Tapioca RBI tree under `sorbet/rbi/`.

```bash
ruby tools/corpus.rb fetch ruby-lsp
ruby tools/type_hints.rb --root corpus/ruby-lsp-git \
  --observations build/hints/ruby-lsp.obs.json \
  --annotations build/hints/ruby-lsp.ann.json --verbose
make projects          # includes build/projects/ruby-lsp/ (114 .cr files)
ruby tools/corpus.rb census ruby-lsp
```

On the pinned 0.26.11 checkout the extractor finds ~12k methods/types across
RBS, inline RBS, Sorbet and Tapioca/YARD sources and ~114 ivar annotations,
in about a second. Feeding the resulting files to `railcar --emit` adds
restrictions such as `node_context : NodeContext` and declarations such as
`@encoding : Encoding` to the emitted Crystal.

## Limits

- Static type files can be incomplete, stale, or describe external gems rather
  than the code being ported. They are a supplement to, not a replacement for,
  runtime observations from `tools/observe.rb`.
- Type hints describe contracts; if a port needs to widen a type, adjust the
  emitted annotation or regenerate the hint file rather than editing the tool's
  output by hand.
- The tool scans source and RBI trees; tests, fixtures, `vscode/`, `jekyll/`,
  `vendor/`, `tmp/` and `.git` are skipped.
- Class names in hints are Ruby names. If a referenced type has no Crystal
  equivalent in the port, the generated annotation will fail to compile; that
  is visible and actionable, which is the point of not silently erasing it.
