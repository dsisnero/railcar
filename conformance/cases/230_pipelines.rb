# Methods that transform and return, chained.
def pipeline(data)
  data
    .map { |row| row.transform_keys(&:to_sym) }
    .select { |row| row[:active] }
    .sort_by { |row| -row[:score] }
    .map { |row| row[:name] }
end

rows = [
  { "name" => "a", "score" => 10, "active" => true },
  { "name" => "b", "score" => 30, "active" => false },
  { "name" => "c", "score" => 20, "active" => true },
]
puts pipeline(rows).inspect

def summarize(items)
  items
    .group_by { |i| i[:kind] }
    .transform_values { |v| v.sum { |i| i[:amount] } }
    .sort_by { |k, _| k.to_s }
    .to_h
end

entries = [
  { kind: "food", amount: 10 },
  { kind: "travel", amount: 100 },
  { kind: "food", amount: 5 },
]
puts summarize(entries).inspect

def flatten_tree(node, acc = [])
  acc << node[:value]
  (node[:children] || []).each { |c| flatten_tree(c, acc) }
  acc
end

tree = { value: 1, children: [{ value: 2, children: [{ value: 4 }] }, { value: 3 }] }
puts flatten_tree(tree).inspect

words = %w[apple banana apple cherry banana apple]
counts = words.each_with_object(Hash.new(0)) { |w, h| h[w] += 1 }
puts counts.sort_by { |w, c| [-c, w] }.to_h.inspect

def word_lengths(text)
  text.split.each_with_object({}) { |w, h| h[w] = w.length }
end
puts word_lengths("to be or not").inspect

numbers = (1..20).to_a
puts numbers.select(&:even?).map { |n| n / 2 }.first(3).sum
