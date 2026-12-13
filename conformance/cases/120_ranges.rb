# Ranges.
puts (1..5).to_a.inspect
puts (1...5).to_a.inspect
puts (1..5).sum
puts (1..5).include?(3)
puts (1..5).include?(9)
puts ('a'..'e').to_a.inspect
puts (1..10).step(2).to_a.inspect
puts (1..5).map { |n| n * n }.inspect
puts (1..5).select(&:even?).inspect
puts (1..5).min
puts (1..5).max
puts (1..5).first
puts (1..5).last
puts (1..5).count
puts (1..Float::INFINITY).first(3).inspect
puts (0...3).each_with_object([]) { |i, acc| acc << i }.inspect
puts (5..1).to_a.inspect
puts ("a".."c").map(&:upcase).inspect
puts [3, 1, 2].sort.reverse.first(2).inspect
puts (1..5).reduce(:*)
puts (1..5).cover?(3)
puts (1..5).size
puts (1..5).to_a.length

case 7
when 1..5 then puts "low"
when 6..10 then puts "high"
end
