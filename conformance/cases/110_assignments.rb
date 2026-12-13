# Assignment forms.
a, b = 1, 2
puts "#{a} #{b}"

a, b = b, a
puts "#{a} #{b}"

first, *rest = [1, 2, 3, 4]
puts "#{first} #{rest.inspect}"

*init, last = [1, 2, 3, 4]
puts "#{init.inspect} #{last}"

(c, d), e = [1, 2], 3
puts "#{c} #{d} #{e}"

x = nil
x ||= 5
puts x
x ||= 9
puts x

y = 1
y &&= 2
puts y
z = nil
z &&= 3
puts z.inspect

n = 1
n += 2
n -= 1
n *= 3
n /= 2
puts n

s = "a"
s += "b"
puts s

arr = [1]
arr << 2
puts arr.inspect

h = {}
h[:k] ||= 0
h[:k] += 1
puts h.inspect

m = 0
m ||= 10
puts m

nested = { a: [1, { b: 2 }] }
value = nested[:a][1][:b]
puts value

puts (defined?(unknown_var)).inspect
puts (defined?(puts)).inspect
