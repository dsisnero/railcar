# Ruby 3 pattern matching.
def classify(value)
  case value
  in Integer then "int"
  in String then "str"
  in [Integer, Integer] then "pair"
  in { name: String } then "named #{value[:name]}"
  else "other"
  end
end

puts classify(1)
puts classify("s")
puts classify([1, 2])
puts classify({ name: "Ada" })
puts classify(1.5)

case [1, [2, 3]]
in [Integer => a, [b, *rest]]
  puts "#{a} #{b} #{rest.inspect}"
end

case { status: "ok", data: { id: 7 } }
in { status: "ok", data: { id: Integer => id } }
  puts "id #{id}"
end

config = { host: "localhost", port: 8080 }
config => { host:, port: }
puts host
puts port

case "hello"
in "hello" then puts "exact"
else puts "no"
end

values = [1, 2, 3]
case values
in [first, *others]
  puts first
  puts others.inspect
end

def safe_div(a, b)
  case [a, b]
  in [_, 0] then nil
  in [Integer => x, Integer => y] then x / y
  end
end
puts safe_div(10, 2).inspect
puts safe_div(10, 0).inspect

matched = { name: "x", age: 30 } in { age: Integer => age }
puts matched
