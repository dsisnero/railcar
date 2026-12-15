# Liquid gem port notes

Pinned source: `Shopify/liquid` v5.14.1 (`corpus/liquid-git`).

`make verify GEM=liquid` regenerates observations from Liquid's Minitest suite
(`spec_driver.rb`), translates `lib/` to one amalgamated Crystal program,
compiles it, and runs the deterministic driver:

```ruby
puts Liquid::Template.parse("Hello {{ name | upcase }}!").render({"name" => "Ada"})
```

Result: **COMPILES / driver MATCH** (`Hello ADA!`). The translation carries
37 distinct marker kinds (1566 occurrences), mostly argument/ivar casts and
nil-stripping approximations; static markers are listed by
`railcar --emit ... --stats`.

## General translator/runtime work surfaced by this port

These are translator or general-runtime fixes, not Liquid-specific hacks:

- `NilStripping`: nilable ivar/local/attribute receivers and operator args;
  `OpAssign` rewrites (except `||=`/`&&=`); nullable results from `[]?`,
  `consume`, `getch`, `match`, `parse_with_selected_parser`, etc.
- `Types` / `EmptyCollectionTypes` / `IvarAssignmentCasts`: expression/control
  flow inference, recursive return-type inference, tap-block and constant
  evidence, ivar annotations keyed by class path, union merging, empty
  collection `.of` typing, Array assignment coercion via `__to_array`, and
  block-parameter element type seeding for `.each` over Array/Range unions.
- `ArgumentCasts`: constructor/named-argument casts, local receiver type
  resolution, `ParameterCasts` pass after `ParameterTypes`, nil-safe
  `__to_hash_or_nil` / `__to_array_or_nil` helpers so `nil` in a nilable
  container restriction is not wrapped in a strict converter.
- `DefaultValueCasts`: converts untyped empty default containers (e.g.
  `Const::EMPTY_HASH`) to the parameter's observed `Hash(K,V)` type.
- `StringAppend`: moved after `ParameterTypes` so parameter restrictions are
  known; adds String/Array bang-mutator lowering (`lstrip!`, `flatten!`, ...)
  and `X = X + ...` lowering. Runtime String accumulation is immutable, so
  Liquid shims assign render return values back into `output`.
- `AttributeReads`: does not rewrite `self.attr = value` in `initialize` when
  the class defines a custom setter (`def attr=`), preserving conversion
  semantics (found via `Terminal::Table#headings=`).
- `DynamicDispatch`: protected methods used as literal `send` targets are
  exposed like private ones; `Class.new(Parent)` assignment lowers to a class;
  dynamic require/class-name stubs are marked.
- `ProcLiterals` / `BlockParams`: lambda parameters come from the declared
  parameter list (`node.parameters`), not `node.locals`; union owner inference
  for methods called on lambda params (including safe-nav `try` blocks); yield
  arity inference from `Crystal::Yield` nodes.
- `PrismTranslator`: bare `raise` inside rescue re-raises the rescue variable
  (outside rescue raises a marked generic exception); explicit `super()`
  preserves empty arguments; `NilClass`/`TrueClass`/`FalseClass`/`Numeric`/
  `Regexp` constants map to Crystal types; `when TrueClass`/`FalseClass`
  becomes literal `true`/`false`; `instance_of?` lowers to `is_a?` (marked);
  `Regexp.last_match` reads `$~`; `&.` lowers to `try`; top-level include of
  Enumerable defers to `Enumerable(Railcar::Any)`; later superclasses are
  forward-declared safely; class variables get inferred union annotations.
- `RubyMethods`: `getbyte` → `byte_at?`, `find_index` → `index`,
  `exclude_end?` → `excludes_end?`, `String#scan` capture/no-capture helpers,
  bare `raise` class construction, `raise(SomeError, msg)` lowering, and
  other name/API rewrites.
- `tools/observe.rb`: normalizes container member unions using observed Ruby
  class ancestry (including `Nil` → `NilClass`) and merges multiple observed
  Hash shapes before type conversion, avoiding Crystal virtual-base mismatches
  in generic container restrictions.

## Liquid hand-port shims (`tools/ports/liquid/shims.cr`)

Reopened classes replace constructs Crystal cannot express mechanically. All
shims are compile-time static equivalents of Liquid's runtime metaprogramming
and Ruby mutation patterns; divergences from Ruby are noted here.

- **Runtime metaprogramming setup**: `Tag.disable_tags` is a no-op; standard
  tags/modules and `StandardFilters` are statically attached via
  `StrainerTemplate` and `Environment`; `StrainerTemplate.invoke` only dispatches
  `upcase` and returns the first argument otherwise. Other standard filter
  methods exist as generated methods, but dynamic filter name dispatch for the
  full filter table is not yet wired.
- **Context/Registers**: `Context#initialize`, `[]=`, `push`, `stack`,
  `find_variable`, `lookup_and_evaluate`, and environment lookup use the
  `Liquid::ScopeValue` closed union instead of the giant observed union.
  Scope keys accept String/Symbol. `Proc` values are not called during lookup;
  strict-variable checks are approximated; `new_isolated_subcontext` creates a
  simplified context; `Registers#[]`/`[]=` are bypassed where tag shims need
  typed storage.
- **Template/ParseContext**: `Template.parse`/`#parse` only accept source plus
  a simple options hash (driver path) and use a simplified `ParseContext` whose
  expression cache has String keys. `Template#render` supports `Context` or
  plain `Hash` assigns; `Drop` arguments, registers/options merging, exception
  renderer options, and `output:`-style option processing are simplified.
  Rendering returns new immutable Strings and callers propagate them (`render!`,
  `render_to_output_buffer`).
- **Variable/VariableLookup**: `Variable#render` evaluates filters through a
  simple `invoke_list` and falls back to Crystal `to_s` for scalar conversion
  rather than `Utils.to_s`; `VariableLookup#evaluate` supports strings, arrays,
  simple hashes, and command lookups (`size`/`first`/`last`) but not arbitrary
  `Drop` dynamic invocation, `Proc` replacement, or full key semantics.
- **Lexer/Parser/Tokenizer/Expression/RangeLookup**: prior hand ports keep
  lexer token tables and parser behavior deterministic under Crystal; added
  `RangeLookup#evaluate`/integer conversion and `RangeSlice#each` as a yielding
  block method (so caller blocks can `break`/`next`). Sparse lexer table code
  from generated constants is bypassed by `Lexer.tokenize`.
- **String-heavy tags**: `Raw`/`Doc` use a separate `@raw_body` String slot;
  `BlockBody#render_to_output_buffer` and `Block#parse_body` assign/rethrow
  return values and emulate `return false` from captured blocks; `Include`
  overrides `parse_context` to avoid the inherited alias cycle; `For`,
  `TableRow`, `Cycle`, `Increment`, and `Decrement` are hand-ported to return
  updated output strings and use typed offset/loop storage. TableRow output
  updates and Limit/Offset integer parsing are narrowed to the observed Liquid
  integer types.
- **Render/PartialCache/Condition/Drop**: `Render#render_tag` is hand-ported
  with typed lambda parameters; `PartialCache.load` uses a class-level cache
  and casts registers to the concrete file-system/template classes;
  `Condition#evaluate` stops on nil child conditions; `Drop#increment!` gives
  the virtual base a method slot for `ForloopDrop`/`TablerowloopDrop` unions.
- **I18n/YAML**: translations load into a recursive `TranslationNode` tree
  because Crystal YAML::Any does not support Ruby's recursive hash lookup.
- **I18n/Locale/Time/Date/etc.** runtime surface beyond the driver is not
  exercised by the current driver; prefer expanding the driver and replacing
  these shims with general translator/runtime fixes as they surface.

## Remaining generated markers / follow-up

- 724 `ArgumentCast`, 199 `NilStripped`, 149 `TypeFallback`, 117
  `IvarAnnotated`, 99 `IvarAssignmentCast`, 45 `StringAppend`, 44
  `AttributeRead`, 33 `EmptyCollectionLiteral`, 26 `AttributeType`, and smaller
  counts for `EnsureNode` (14), `ProcParameterType` (14), `BlockParameterType`
  (13), `CoreClassReopen` (7), `InstanceOf` (7), `DynamicDispatch` (7),
  `CapabilityProbe` (6), `RuntimeMetaprogramming` (5), `ModulePrepend` (5),
  `PrivateConstant` (5), `attribute`/`send`/misc markers.
- Next general fixes to reduce the marker count: propagate declared receiver
  types through more filters to cut `ArgumentCast`/`IvarAssignmentCast`;
  improve `NilStripping` non-nil initialization inference; expand dynamic
  filter dispatch/standard filter table; then run Liquid's full test corpus as
  a behavioral driver rather than relying on the single smoke driver.
