# Classes: state, inheritance, super, comparison.
class Animal
  attr_reader :name
  attr_accessor :sound

  def initialize(name, sound = "...")
    @name = name
    @sound = sound
  end

  def speak
    "#{@name} says #{@sound}"
  end

  def to_s
    "Animal(#{@name})"
  end

  def self.kingdom
    "Animalia"
  end

  protected

  def internal
    "#{@name} protected"
  end
end

class Dog < Animal
  def initialize(name)
    super(name, "woof")
  end

  def speak
    "Dog: " + super
  end

  def fetch
    "#{@name} fetches"
  end
end

a = Animal.new("Cat", "meow")
puts a.speak
puts a.name
a.sound = "purr"
puts a.speak
puts a.to_s
puts Animal.kingdom

d = Dog.new("Rex")
puts d.speak
puts d.fetch
puts d.is_a?(Animal)
puts d.is_a?(Dog)
puts d.class
puts a.class.name

class Temperature
  include Comparable
  attr_reader :degrees
  def initialize(degrees)
    @degrees = degrees
  end
  def <=>(other)
    degrees <=> other.degrees
  end
end

temps = [Temperature.new(30), Temperature.new(10), Temperature.new(20)]
puts temps.sort.map(&:degrees).inspect
puts (temps.max.degrees)
puts (Temperature.new(5) < Temperature.new(10))

class Counter
  def initialize
    @count = 0
  end
  def increment
    @count += 1
    self
  end
  def to_i
    @count
  end
end
puts Counter.new.increment.increment.increment.to_i

class Stack
  def initialize
    @items = []
  end
  def push(item)
    @items.push(item)
    self
  end
  def pop
    @items.pop
  end
  def size
    @items.size
  end
  def empty?
    @items.empty?
  end
end
s = Stack.new
s.push(1).push(2)
puts s.pop
puts s.size
puts s.empty?
