# Modules, constants, boolean operators, unless, return and ranges.
module Greeting
  DEFAULT = "hello"

  def self.shout(text)
    return text.upcase unless text.empty?
    "empty"
  end
end

x = 1
puts Greeting.shout("hi") if x > 0 && x < 5
puts Greeting.shout("") || "fallback"
puts Greeting::DEFAULT
puts (1..3).to_a.inspect
puts (1...3).to_a.inspect
puts (1..5).sum
puts (1..10).step(3).to_a.inspect

def sign(n)
  return :zero if n.zero?
  n > 0 && n < 100 ? :small : :large
end
puts sign(0).inspect
puts sign(5).inspect
puts sign(500).inspect
