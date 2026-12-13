# Conditionals: modifiers, unless, ternaries, case/when.
x = 7
puts "big" if x > 5
puts "big" unless x < 5
puts x > 5 ? "yes" : "no"
puts x.even? ? "even" : "odd"

if x > 10
  puts "huge"
elsif x > 5
  puts "medium"
else
  puts "small"
end

unless x > 10
  puts "not huge"
else
  puts "huge"
end

def describe(v)
  case v
  when Integer then "int #{v}"
  when String then "str #{v}"
  when nil then "nil"
  else "other"
  end
end
puts describe(1)
puts describe("a")
puts describe(nil)
puts describe(1.5)

grade = "B"
puts(case grade
     when "A" then "excellent"
     when "B", "C" then "good"
     else "unknown"
     end)

puts(case 42
     when 1..10 then "low"
     when 11..100 then "mid"
     else "high"
     end)

value = 0
puts value.zero? ? "zero" : "nonzero"
puts !value.zero?
puts (x > 3) && (x < 10)
puts (x > 100) || (x < 10)
puts nil.to_a.inspect
puts "truthy" if "string"
puts "truthy" if 0
puts "falsy" if false
puts "falsy" if nil
