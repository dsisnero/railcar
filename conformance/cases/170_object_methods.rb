# Object protocol.
class Thing
  def initialize
    @value = 1
  end
  def value
    @value
  end
end

t = Thing.new
puts t.class
puts t.class.name
puts t.is_a?(Thing)
puts t.is_a?(Object)
puts t.respond_to?(:value)
puts t.respond_to?(:missing)

puts 5.is_a?(Integer)
puts 5.nil?
puts nil.nil?
puts 5.tap { |x| print "tapped #{x} " }.to_s
puts 5.then { |x| x + 1 }
puts 5.itself
puts "a".frozen?
puts :sym.frozen?
puts 5.frozen?

puts [3, 1, 2].sort.then { |a| a.first }
puts({ a: 1 }.tap { |h| h[:b] = 2 }.inspect)
puts (1..3).to_a.map(&:to_s).each_with_index.map { |s, i| "#{i}#{s}" }.inspect
puts Object.new.inspect.start_with?("#<")
puts 5.to_s(2)
puts Integer("42")
puts Float("1.5")
puts String(:abc)
puts Array(1)
puts [1, 2].to_s
puts nil.to_s.inspect
puts nil.to_a.inspect
puts nil.to_i
puts "".empty?
