# Modules: include, extend, module_function, namespacing, constants.
module Greetable
  def greet
    "Hello from #{self.class}"
  end
end

module Countable
  def count_up(n)
    (1..n).to_a
  end

  def self.helper
    "module method"
  end

  module_function

  def utility
    "utility"
  end
end

class Person
  include Greetable
  include Countable
  def initialize(name)
    @name = name
  end
  def to_s
    @name
  end
end

p = Person.new("Ada")
puts p.greet
puts p.count_up(3).inspect
puts Countable.helper
puts Countable.utility

module Extendable
  def extra
    "extended"
  end
end

obj = Object.new
obj.extend(Extendable)
puts obj.extra

module Outer
  VERSION = "1.0"
  module Inner
    def self.label
      "inner"
    end
  end
end
puts Outer::VERSION
puts Outer::Inner.label

module Mixin
  def self.included(base)
    base.extend(ClassMethods)
  end
  module ClassMethods
    def kind
      "mixed in"
    end
  end
end

class Uses
  include Mixin
end
puts Uses.kind

puts String.ancestors.include?(Comparable)
puts 5.method(:+).call(3)
