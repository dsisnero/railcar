# Runtime symbol conversion from values that match literals in the program.
label = "item"
puts label.dup.to_sym.inspect
puts :item.inspect
prefix = "na"
puts "#{prefix}me".to_sym.inspect
puts :name.inspect
