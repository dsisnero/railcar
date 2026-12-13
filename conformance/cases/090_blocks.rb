# Blocks, procs and lambdas.
def each_of(items)
  items.each { |i| yield i }
end
each_of([1, 2, 3]) { |i| puts "yielded #{i}" }

double = ->(x) { x * 2 }
puts double.call(5)
puts double.(6)
puts double[7]

add = lambda { |a, b| a + b }
puts add.call(1, 2)

square = proc { |x| x * x }
puts square.call(4)

def take_block(&blk)
  blk.call(3)
end
puts take_block { |n| n * n }
puts take_block(&double)

def optional_block
  if block_given?
    yield
  else
    :none
  end
end
puts optional_block
puts optional_block { :some }

puts [1, 2, 3].map(&:to_s).inspect
puts %w[a b].map(&:upcase).inspect
puts [1, 2, 3].select(&:odd?).inspect

def yield_many
  yield 1, 2
end
yield_many { |a, b| puts "#{a}-#{b}" }

puts([1, 2, 3].map { |x| x * 2 }.select { |x| x > 2 }.inspect)

def compose(f, g)
  ->(x) { f.call(g.call(x)) }
end
puts compose(double, square).call(3)

counter = 0
increment = proc { counter += 1 }
3.times { increment.call }
puts counter

puts [[1, 2], [3, 4]].map { |a, b| a + b }.inspect

def traced(name)
  result = yield
  "#{name}=#{result}"
end
puts traced("sum") { 1 + 2 }
