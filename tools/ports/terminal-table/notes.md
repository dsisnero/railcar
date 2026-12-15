# terminal-table port notes

Target: `terminal-table` v4.1.0 (fresh checkout in `corpus/terminal-table-git`).

## Inputs

- `annotations.json`: instance-variable types that observations could not
  prove, especially union/shape details for `Border`, `Style`, `Cell`, `Row`,
  and `Table`.
- `shims.cr`: hand ports appended after the translated gem classes and before
  the driver. Each section states what Ruby feature it replaces.
- `spec_driver.rb`: runs the gem's RSpec suite under `tools/observe.rb` to
  collect observations from real usages.
- `driver.rb`: the stdout oracle executed under Ruby and Crystal.

## Hand ports and approximations

- `Unicode::DisplayWidth.of` is external (`unicode/display_width` gem).
  The shim counts Unicode code points; wide/combining characters differ from
  the Ruby gem's display-width table.
- `Style#on_change` uses runtime singleton-method definition in Ruby. The shim
  stores callbacks and overrides `width=` to invoke them.
- Property getters `padding_left`, `padding_right`, `margin_left`, and
  `all_separators` are narrowed to non-nil because `Style.defaults` always
  initializes them; the generated property declarations are nilable since
  Crystal cannot see through `apply`.
- `Border` base stubs exist only because Ruby dispatches to subclass methods
  through a base-class-typed field; concrete borders override them.
- `UnicodeBorder#horizontal` is hand-ported to narrow border-table lookups to
  non-nil `String` values; the generated method now uses the finite-symbol
  lookup (`T000 DynamicSymbol`) rather than a String approximation.
- `AsciiBorder`/`UnicodeBorder` `vertical` and `horizontal` return `Array(String)`
  with `not_nil!` because the generated border table access is nilable.
- `Row#crossings` uses `@cells[0...-1]` directly; `IndexAccess` turns range
  slices into nil-returning `[]?`.
- `recalc_column_widths` is hand-ported using typed Hash tables because the
  Ruby DP builds ragged `dp[colspan][index][offset]` arrays/hashes whose
  element type is a container union.
- `Table#title_cell_options` narrows `@title` to non-nil behind its existing
  nil guard so the hash matches `Row#initialize`'s observed shape.

Remaining untranslated markers are reported by `verify`; methods not on the
driver path (e.g. `Table#column`'s dynamic send, `Table#yield_or_eval`,
`Cell#inspect`) stay marked stubs.
