# Heredocs and multi-line strings.
name = "World"
plain = <<-TEXT
Hello, #{name}
second line
TEXT
puts plain

squiggly = <<~SQL
  SELECT *
    FROM users
  WHERE id = 1
SQL
puts squiggly

puts <<~ONE + <<~TWO
  first
ONE
  second
TWO

text = "line one\nline two\nline three"
puts text.lines.length
puts text.lines.first
text.lines.each_with_index { |l, i| print "#{i}:#{l}" }

puts "tab\there"
puts "backslash\\done"
puts 'no #{interp} here'
puts "#{1 + 1} and #{[1, 2].size}"
puts "multi #{["a", "b"].map(&:upcase).join(",")} end"
puts %Q(double #{name})
puts %q(single #{name})
puts "a" "b"
