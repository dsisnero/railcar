# Struct, Data-like value objects.
Point = Struct.new(:x, :y) do
  def dist
    Math.sqrt(x * x + y * y)
  end
end

p1 = Point.new(3, 4)
puts p1.x
puts p1.y
puts p1.dist
puts p1.to_a.inspect
puts (p1 == Point.new(3, 4))
puts (p1 == Point.new(1, 1))
p1.x = 10
puts p1.x

Pair = Struct.new(:left, :right, keyword_init: true)
pair = Pair.new(left: 1, right: 2)
puts pair.left
puts pair.to_h.inspect

Named = Struct.new(:a, :b)
puts Named.members.inspect
puts Named.new(1, 2).values.inspect
puts Named.new(1, 2).to_h.inspect

class Money
  attr_reader :cents
  def initialize(cents)
    @cents = cents
  end
  def +(other)
    Money.new(cents + other.cents)
  end
  def ==(other)
    other.is_a?(Money) && cents == other.cents
  end
  def to_s
    format("$%.2f", cents / 100.0)
  end
end

puts (Money.new(150) + Money.new(99)).to_s
puts (Money.new(1) == Money.new(1))
puts (Money.new(1) == Money.new(2))
puts Money.new(250).to_s
