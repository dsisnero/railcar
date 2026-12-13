# String methods beyond the basics.
s = "The quick brown fox"
puts s.scan(/\w+/).inspect
puts s.match?(/quick/)
puts s.sub(/quick/) { |m| m.upcase }
puts s.tr("aeiou", "*").inspect
puts s.squeeze.inspect
puts "  pad  ".lstrip + "|"
puts "  pad  ".rstrip + "|"
puts s.slice(4, 5)
puts s[4, 5]
puts s[/\w+o/]
puts s.count("o")
puts s.delete(" ")
puts s.delete_prefix("The ")
puts s.delete_suffix(" fox")
puts s.chars.length
puts s.each_char.first(3).join
puts s.split.length
puts "a-b_c".split(/[-_]/).inspect
puts s.upcase.downcase.capitalize
puts "hello".capitalize
puts "hello world".capitalize
puts "hELLO".swapcase
puts "abc".succ
puts "az".succ
puts "x".ord
puts 120.chr
puts "abc".casecmp("ABC")
puts "abc".casecmp?("ABC")
puts "a".center(3, "ab")
puts "%.3s" % "abcdef"
puts "hello"[0]
puts "hello"[-1]
puts "hello".length.zero?
puts "hello world".start_with?("hello", "hi")
puts "hello world".end_with?("world", "x")
puts "CamelCase".gsub(/([A-Z])/) { "_" + $1.downcase }
puts "one two".split.map(&:capitalize).join(" ")
puts "abc".each_byte.to_a.length
puts "abc".sum
