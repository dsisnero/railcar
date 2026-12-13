# Array basics.
a = [3, 1, 4, 1, 5, 9, 2, 6]
puts a.length
puts a.first
puts a.last
puts a[2]
puts a[1, 3].inspect
puts a[1..3].inspect
puts a.map { |n| n * 2 }.inspect
puts a.select { |n| n.even? }.inspect
puts a.reject { |n| n.even? }.inspect
puts a.reduce(0) { |s, n| s + n }
puts a.sum
puts a.uniq.inspect
puts a.sort.inspect
puts a.sort.reverse.inspect
puts a.include?(5)
puts a.index(1)
puts [[1, 2], [3, 4]].flatten.inspect
puts [1, nil, 2, nil].compact.inspect
puts a.max
puts a.min
puts a.count { |n| n > 3 }
puts a.each_slice(3).to_a.inspect
puts a.take(3).inspect
puts a.drop(3).inspect
puts a.zip(%w[a b c]).inspect
puts [1, 2] + [3]
puts a.join(", ")
puts Array.new(3) { |i| i * i }.inspect
puts a.each_with_index.map { |n, i| n * i }.inspect
puts a.group_by { |n| n.even? }.inspect
puts a.partition { |n| n > 3 }.inspect
puts a.each_with_object([]) { |n, acc| acc << n if n > 4 }.inspect
puts a.sort_by { |n| -n }.inspect
puts a.min_by { |n| (n - 3).abs }
puts a.max_by { |n| (n - 3).abs }
puts a.find { |n| n > 3 }
puts a.any? { |n| n > 8 }
puts a.all? { |n| n > 0 }
puts a.none? { |n| n > 100 }
puts a.tally.inspect
puts a.flat_map { |n| [n, n] }.inspect
puts a.filter_map { |n| n * 2 if n.odd? }.inspect
puts a.chunk_while { |x, y| (x - y).abs == 1 }.to_a.inspect
puts a.inject(:+)
puts a.each_cons(2).to_a.length
puts a.sum { |n| n * n }
puts a.select(&:odd?).inspect
puts %w[apple Banana cherry].sort.inspect
