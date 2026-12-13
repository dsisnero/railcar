# Regression guard for String#length -> String#size.
#
# Ruby's String#length counts characters. Crystal's String#size also counts
# characters (bytesize is the byte count), so the rename is exact. This case
# pins that across ASCII, Latin-1, CJK and emoji so a future change to the
# mapping can't quietly introduce a byte-vs-character bug.
puts "hello".length
puts "héllo".length
puts "日本語".length
puts "🙂".length
puts "héllo".bytesize
puts "héllo".size
