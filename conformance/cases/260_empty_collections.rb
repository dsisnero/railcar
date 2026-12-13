# Empty collections get their element type inferred from usage.
def upcased(words)
  result = []
  words.each { |w| result << w.upcase }
  result
end
puts upcased(%w[ab cd]).inspect

def doubled(nums)
  acc = []
  nums.each { |n| acc << n * 2 }
  acc
end
puts doubled([1, 2, 3]).inspect

def labels
  list = []
  list << :alpha
  list << :beta
  list.inspect
end
puts labels

def ratios(nums)
  acc = []
  nums.each { |n| acc << n * 1.5 }
  acc
end
puts ratios([1, 2]).inspect
