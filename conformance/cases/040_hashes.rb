# Hash surface.
h = { "a" => 1, "b" => 2, "c" => 3 }
puts h.size
puts h["a"]
puts h.fetch("b")
puts h.fetch("zz", 99)
puts h.key?("a")
puts h.keys.sort.inspect
puts h.values.sort.inspect
puts h.to_a.inspect
puts h.map { |k, v| "#{k}=#{v}" }.join("&")
puts h.select { |_, v| v.odd? }.inspect
puts h.reject { |_, v| v.odd? }.inspect
puts h.merge({ "d" => 4 }).size
puts h.dig("a")
puts h.transform_values { |v| v * 10 }.inspect
puts h.transform_keys(&:upcase).inspect
puts h.invert.inspect
puts h.sort_by { |k, _| k }.inspect
puts h.min_by { |_, v| v }.inspect
puts h.each_with_object({}) { |(k, v), acc| acc[v] = k }.inspect
puts h.sum { |_, v| v }
puts h.count { |_, v| v > 1 }

words = %w[apple avocado banana blueberry]
by_letter = words.group_by { |w| w[0] }
puts by_letter.keys.sort.inspect
puts by_letter["a"].inspect

freq = Hash.new(0)
"mississippi".each_char { |c| freq[c] += 1 }
puts freq.inspect

nested = { a: { b: { c: 42 } } }
puts nested.dig(:a, :b, :c)
puts({ x: 1 }.to_a.inspect)
puts Hash[[[:k, :v]]].inspect
puts h.each_pair.map { |k, v| k }.inspect
puts h.any? { |_, v| v == 2 }
puts h.find { |_, v| v > 1 }.inspect
puts h.partition { |_, v| v.odd? }.map(&:size).inspect
puts h.flat_map { |k, v| [k, v] }.inspect
