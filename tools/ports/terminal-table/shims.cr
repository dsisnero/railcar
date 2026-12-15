
# --- terminal-table hand-port shims ---
# External gem: unicode-display_width. Counts grapheme code points as width 1;
# wide/combining characters need a richer width table for full parity.
module Unicode
  module DisplayWidth
    def self.of(value : String) : Int32
      value.size
    end
  end
end

module Terminal
  class Table
    class Style
      @on_change_callbacks = [] of Proc(Symbol, Railcar::Any, Nil)

      def on_change(attr : Symbol, &block : Symbol, Railcar::Any ->)
        @on_change_callbacks << ->(name : Symbol, value : Railcar::Any) do
          block.call(name, value)
          nil
        end
      end

      def width=(val : Int32 | Nil)
        @width = val
        @on_change_callbacks.each { |cb| cb.call(:width, val) }
      end

      def padding_left : Int32
        @padding_left.not_nil!
      end

      def padding_right : Int32
        @padding_right.not_nil!
      end

      def margin_left : String
        @margin_left.not_nil!
      end

      def all_separators : Bool
        @all_separators.not_nil!
      end
    end
  end
end

module Terminal
  class Table
    # Base Border has no visual methods; only subclasses implement them. Crystal
    # needs them on the base type for calls through a @border : Border field.
    class Border
      def vertical
        raise NotImplementedError.new("Terminal::Table::Border#vertical")
      end

      def horizontal(type : Symbol)
        raise NotImplementedError.new("Terminal::Table::Border#horizontal")
      end

      def remove_verticals
        raise NotImplementedError.new("Terminal::Table::Border#remove_verticals")
      end

      def remove_horizontals
        raise NotImplementedError.new("Terminal::Table::Border#remove_horizontals")
      end
    end
  end
end

module Terminal
  class Table
    # Hand port of UnicodeBorder#horizontal: the runtime `type.to_s.sub(...).to_sym`
    # was approximated as a String (T000 DynamicSymbol), which cannot index the
    # Symbol-keyed border table. Enumerate the finite symbol cases instead.
    class UnicodeBorder
      def vertical : Array(String)
        [maybeleft(:yw).not_nil!, @data.not_nil![:y]?.not_nil!, mayberight(:ye).not_nil!]
      end

      def horizontal(type : Symbol) : Array(String)
        unless ALLOWED_SEPARATOR_BORDER_STYLES.includes?(type)
          raise ArgumentError.new("Border type is #{type.inspect}, must be one of #{ALLOWED_SEPARATOR_BORDER_STYLES.inspect}")
        end
        keys = case type
               when :top
                 [:nw, :nx, :n, :ne, :n, nil]
               when :bot
                 [:sw, :sx, :s, :se, nil, :s]
               when :double
                 [:aw, :ax, :ai, :ae, :ad, :au]
               when :thick, :thick_dash, :thick_dot3, :thick_dot4,
                    :heavy, :heavy_dash, :heavy_dot3, :heavy_dot4,
                    :bold, :bold_dash, :bold_dot3, :bold_dot4
                 xref = case type
                        when :thick, :heavy, :bold                     then :bx
                        when :thick_dash, :heavy_dash, :bold_dash      then :bx_dash
                        when :thick_dot3, :heavy_dot3, :bold_dot3      then :bx_dot3
                        else                                                :bx_dot4
                        end
                 [:bw, xref, :bi, :be, :bd, :bu]
               when :dash, :dot3, :dot4
                 xref = case type
                        when :dash then :x_dash
                        when :dot3 then :x_dot3
                        else            :x_dot4
                        end
                 [:w, xref, :i, :e, :dn, :up]
               else
                 [:w, :x, :i, :e, :dn, :up]
               end
        rval = keys.map { |key| @data.not_nil![key]?.not_nil! }
        rval[0] = "" unless @left
        rval[3] = "" unless @right
        rval
      end
    end
  end
end

module Terminal
  class Table
    class AsciiBorder
      def vertical : Array(String)
        [maybeleft(:y).not_nil!, @data.not_nil![:y]?.not_nil!, mayberight(:y).not_nil!]
      end

      def horizontal(_type : Symbol) : Array(String)
        x = @data.not_nil![:x]?.not_nil!
        i = @data.not_nil![:i]?.not_nil!
        [maybeleft(:i).not_nil!, x, i, mayberight(:i).not_nil!, i, i]
      end
    end
  end
end

module Terminal
  class Table
    class Row
      def crossings : Array(Int32)
        idx = 0
        @cells[0...-1].map do |c|
          idx += c.colspan
        end
      end
    end
  end
end

module Terminal
  class Table
    # Hand port of recalc_column_widths. The Ruby version builds a ragged
    # `dp[colspan][index][offset]` nested Array/Hash whose element type cannot
    # be inferred without a runtime union of containers. Use explicit
    # Hash(Int32, ...) tables and the same DP recurrence.
    private def recalc_column_widths
      @require_column_widths_recalc = false
      n_cols = number_of_columns
      space_width = cell_spacing
      return if n_cols == 0

      all_rows = headings_with_rows
      all_rows << Row.new(self, [title_cell_options]) unless @title.nil?

      initial = {} of Int32 => Hash(Int32, Hash(Int32, Int32))
      all_rows.each do |row|
        index = 0
        row.cells.each do |cell|
          cell_value = cell.value_for_column_width_recalc
          cell_width = Unicode::DisplayWidth.of(cell_value.to_s)
          colspan = cell.colspan
          by_index = (initial[colspan] ||= {} of Int32 => Hash(Int32, Int32))
          offsets = (by_index[index] ||= {0 => 0})
          offsets[colspan] = 0 unless offsets.has_key?(colspan)
          current = offsets[colspan]
          offsets[colspan] = {cell_width, current}.max
          index += colspan
        end
      end

      processed = {} of Int32 => Hash(Int32, Hash(Int32, Array(Int32)))
      (1..n_cols).each do |colspan|
        processed[colspan] = {} of Int32 => Hash(Int32, Array(Int32))
        (0..(n_cols - colspan)).each do |index|
          offsets = initial[colspan]?.try(&.[index]?) || {0 => 1}
          (1...colspan).each do |offset|
            left_colspan = offset
            left_width = processed[left_colspan][index].keys.first
            right_colspan = colspan - left_colspan
            right_width = processed[right_colspan][index + offset].keys.first
            offsets[offset] = left_width + right_width + space_width
          end

          rmap = {} of Int32 => Array(Int32)
          offsets.keys.sort.each do |offset|
            width = offsets[offset]
            (rmap[width] ||= [] of Int32) << offset
          end
          sorted = {} of Int32 => Array(Int32)
          rmap.keys.sort { |a, b| b <=> a }.each do |width|
            sorted[width] = rmap[width]
          end
          processed[colspan][index] = sorted
        end
      end

      @column_widths = Array(Int32).new(n_cols, 0)
      full_width = processed[n_cols][0].keys.first
      wanted = style.width
      unless wanted.nil?
        new_width = wanted - space_width - style.border_y_width
        if new_width < full_width
          raise "Table width exceeds wanted width of #{wanted} characters."
        end
        full_width = new_width
      end
      resolve_column_widths(processed, space_width, n_cols, full_width, 0)
    end

    private def resolve_column_widths(processed : Hash(Int32, Hash(Int32, Hash(Int32, Array(Int32)))),
                                      space_width : Int32, colspan : Int32,
                                      full_width : Int32, index : Int32) : Nil
      if colspan == 1
        @column_widths[index] = full_width
        return
      end

      candidates = processed[colspan][index].values.flatten
      offset = candidates[0]
      offset = candidates[1] if offset == colspan

      left_colspan = offset
      left_index = index
      left_width = processed[left_colspan][left_index].keys.first

      right_colspan = colspan - left_colspan
      right_index = index + offset
      right_width = processed[right_colspan][right_index].keys.first

      total_non_space_width = full_width - (colspan - 1) * space_width
      ref_column_width = total_non_space_width // colspan
      remainder = total_non_space_width % colspan
      rem_left_width = {remainder, left_colspan}.min
      rem_right_width = remainder - rem_left_width
      ref_left_width = ref_column_width * left_colspan +
                       (left_colspan - 1) * space_width + rem_left_width
      ref_right_width = ref_column_width * right_colspan +
                        (right_colspan - 1) * space_width + rem_right_width

      if left_width <= ref_left_width && right_width <= ref_right_width
        left_width = ref_left_width
        right_width = ref_right_width
      else
        if left_width > ref_left_width
          right_width = full_width - left_width - space_width
        else
          left_width = full_width - right_width - space_width
        end
      end

      resolve_column_widths(processed, space_width, left_colspan, left_width, left_index)
      resolve_column_widths(processed, space_width, right_colspan, right_width, right_index)
    end
  end
end

module Terminal
  class Table
    # The generated method's hash value includes Nil because @title is
    # annotated String | Nil, but it is only called behind a nil guard. Give
    # the hash the non-nil shape Row#initialize's observation accepts.
    private def title_cell_options : Hash(Symbol, String | Int32 | Symbol)
      {:value => @title.not_nil!, :alignment => :center, :colspan => number_of_columns}
    end
  end
end
