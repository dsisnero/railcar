# A custom Enumerable.
class Collection
  include Enumerable

  def initialize(items)
    @items = items
  end

  def each
    return to_enum(:each) unless block_given?
    @items.each { |i| yield i }
    self
  end

  def size
    @items.size
  end
end

c = Collection.new([3, 1, 4, 1, 5])

puts c.map { |x| x * 2 }.inspect
puts c.select(&:odd?).inspect
puts c.reject(&:odd?).inspect
puts c.sort.inspect
puts c.min
puts c.max
puts c.sum
puts c.include?(4)
puts c.count
puts c.first
puts c.first(2).inspect
puts c.each_with_index.map { |x, i| [i, x] }.inspect
puts c.each_slice(2).to_a.inspect
puts c.group_by(&:even?).inspect
puts c.sort_by { |x| -x }.inspect
puts c.to_a.inspect
puts c.reduce(:+)
puts c.each_cons(2).count
puts c.partition(&:even?).map(&:size).inspect
puts c.min_by { |x| (x - 3).abs }
puts c.tally.inspect
puts c.any? { |x| x > 4 }
puts c.all? { |x| x > 0 }
puts c.find { |x| x > 3 }
puts c.zip(%w[a b c d e]).inspect
puts c.flat_map { |x| [x, x] }.length
