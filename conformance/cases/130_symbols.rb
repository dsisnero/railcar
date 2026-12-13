# Symbols and inspects.
s = :hello
puts s.inspect
puts s.to_s
puts "world".to_sym.inspect
puts s == :hello
puts s.equal?(:hello)
puts %i[a b c].inspect
puts %w[x y z].inspect
puts({ name: "Ada", role: "admin" }.inspect)
puts ["a", 1, nil, :s, 1.5].inspect
puts [1, [2, [3]]].inspect
puts nil.inspect
puts true.inspect
puts 1.0.inspect
puts 1e10.inspect
puts "quote\"d".inspect
puts 'single'.inspect
puts :"with space".inspect
puts(:"dynamic#{1 + 1}".inspect)
puts (1..3).inspect
puts({ a: { b: 1 } }.keys.inspect)
puts [[:a, 1]].to_h.inspect
puts({ a: 1 }.to_a.flatten.inspect)
puts :upcase.to_proc.call("hi")
puts %w[a b].map(&:to_sym).inspect
puts Hash.new(0)[:missing]
puts({}.empty?)
puts({ a: 1 }.size)
puts :a <=> :b
puts :a.to_s < :b.to_s
