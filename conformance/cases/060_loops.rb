# Loops and loop control.
i = 0
while i < 3
  puts "while #{i}"
  i += 1
end

j = 3
until j.zero?
  puts "until #{j}"
  j -= 1
end

k = 0
loop do
  k += 1
  next if k == 2
  break if k > 4
  puts "loop #{k}"
end

total = 0
(1..10).each do |n|
  next if n.even?
  break if n > 7
  total += n
end
puts "total #{total}"

found = [1, 2, 3, 4].each do |n|
  break n * 100 if n == 3
end
puts found

result = catch(:done) do
  (1..5).each do |n|
    throw :done, n * 2 if n == 4
  end
  :never
end
puts result

x = 0
x += 1 while x < 5
puts x

y = 10
y -= 2 until y < 4
puts y

n = 0
until n >= 3
  n += 1
end
puts n

outer = []
[1, 2].each do |a|
  [3, 4].each do |b|
    next if b == 4
    outer << a * b
  end
end
puts outer.inspect
