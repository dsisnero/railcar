# Strings: the everyday core-API surface.
name = "  Crystal Transpiler  "
puts name.strip
puts name.strip.upcase
puts name.strip.downcase
puts name.strip.length
puts "hello world".sub("world", "ruby")
puts "hello world".gsub("o", "0")
puts "a,b,c".split(",").join("-")
puts "abcdef".chars.first(3).join("|")
puts "hello".include?("ell")
puts "hello".start_with?("he")
puts "hello".end_with?("lo")
puts "hello".index("l")
puts "hi".center(10, "*")
puts "hi".ljust(6, ".") + "|"
puts "hi".rjust(6, ".") + "|"
puts "ab" * 3
puts "racecar".reverse
puts "abc".bytes.length
puts "42".to_i + 1
puts "3.5".to_f * 2
puts 42.to_s + "!"
puts :symbol.to_s
puts "symbol".to_sym.inspect
puts "Hello" + " " + "World"
line = "one"
line << " two"
puts line
puts format("%s has %d chars", "abc", 3)
