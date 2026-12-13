# Exceptions.
class AppError < StandardError; end
class DetailedError < AppError
  def initialize(msg, code)
    super(msg)
    @code = code
  end
  attr_reader :code
end

def risky(n)
  raise ArgumentError, "too small" if n < 0
  raise DetailedError.new("boom", 42) if n.zero?
  n * 2
end

[[5, nil], [-1, :rescued], [0, :rescued]].each do |n, _|
  begin
    puts "value #{risky(n)}"
  rescue ArgumentError => e
    puts "argument: #{e.message}"
  rescue DetailedError => e
    puts "detailed: #{e.message} (#{e.code})"
  rescue StandardError => e
    puts "standard: #{e.message}"
  ensure
    puts "ensure ran"
  end
end

begin
  puts "no exception"
rescue
  puts "never"
else
  puts "else ran"
ensure
  puts "ensure after else"
end

attempts = 0
begin
  attempts += 1
  raise "transient" if attempts < 2
  puts "succeeded on attempt #{attempts}"
rescue RuntimeError => e
  retry
end

def raise_unless(ok)
  raise ArgumentError, "needs ok" unless ok
  "fine"
end
puts raise_unless(true)
begin
  raise_unless(false)
rescue => e
  puts e.class
  puts e.message
end

puts StandardError.ancestors.include?(Exception)
puts (begin; 1 / 0; rescue ZeroDivisionError; :div; end)
