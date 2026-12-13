# Multiple assignment and regex literals.
a, b = 1, 2
puts a + b

first, *rest = [10, 20, 30]
puts first
puts rest.inspect

def split_pair(pair)
  x, y = pair
  "#{x}-#{y}"
end
puts split_pair([7, 8])

class Holder
  def initialize
    @a, @b = "p", "q"
  end

  def show
    "#{@a}#{@b}"
  end
end
puts Holder.new.show

puts "Hello" =~ /ell/ ? "match" : "no match"
puts "ABC".match(/b/i) ? "case-insensitive" : "no"
word = "x"
puts "axb" =~ /a#{word}b/ ? "interpolated" : "no"
puts "no digits here" =~ /\d/ ? "digits" : "no digits"
