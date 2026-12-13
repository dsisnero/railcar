# Formatting.
puts format("%d items", 5)
puts format("%05d", 42)
puts format("%.2f", 3.14159)
puts format("%8.3f|", 3.14159)
puts format("%-8s|", "left")
puts format("%8s|", "right")
puts format("%s=%d", "x", 7)
puts format("%%literal")
puts format("%x", 255)
puts format("%o", 8)
puts format("%b", 5)
puts format("%e", 1234.5678)
puts format("%+.1f", 2.5)
puts sprintf("%03d-%03d", 7, 8)
puts "%s has %d" % ["abc", 3]
puts "%-5s|%-5s|" % %w[a b]
puts format("%c", 65)
puts format("%p", :sym)
puts format("%s", nil).inspect
puts format("%08.2f", -1.5)
puts 12.345.round(2).to_s
puts 1.0.to_s
puts 100.0.to_i
puts 3.99.to_i
puts "%d%%" % 50
puts format("%s", [1, 2].inspect)
