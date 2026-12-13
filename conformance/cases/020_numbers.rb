# Integer, Float and numeric iteration.
puts 7 / 2
puts 7 % 2
puts(-7 / 2)
puts 2**10
puts 10.abs
puts(-10.abs)
puts 3.14.round
puts 3.14159.round(2)
puts 3.1.ceil
puts 3.9.floor
puts 1.0 / 3
puts 12345.digits.inspect
puts 255.to_s(16)
puts 4.0 / 2
puts Integer === 4
puts 7.fdiv(2)
sum = 0
1.upto(5) { |i| sum += i }
puts sum
3.downto(1) { |i| print i }
puts
(1..10).step(3) { |i| print i }
puts
4.times { |i| print i }
puts
puts 10.zero?
puts 0.zero?
puts(-5.abs == 5)
