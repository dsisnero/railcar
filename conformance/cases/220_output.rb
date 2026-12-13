# Output primitives.
print "no newline"
print "\n"
puts
puts "one", "two"
p "inspect form"
p 42
p :sym
p [1, [2]]
puts [1, 2].inspect
$stdout.puts "via stdout"
$stdout.print "via print\n"
STDOUT.puts "via STDOUT"
puts nil.inspect
puts 1.to_s
print 1, 2, "\n"

puts "line1\nline2"
