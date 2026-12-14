# case/when, begin/rescue/ensure, while, yield and operator assignment.
def classify(n)
  case n
  when 0 then "zero"
  when 1..9 then "small"
  else "big"
  end
end
puts classify(0)
puts classify(5)
puts classify(50)

def risky(flag)
  begin
    raise "boom" if flag
    "ok"
  rescue => e
    "rescued #{e.message}"
  end
end
puts risky(false)
puts risky(true)

def countdown(n)
  steps = []
  while n > 0
    steps << n
    n -= 1
  end
  steps
end
puts countdown(3).inspect

def each_one
  yield 1
  yield 2
end
each_one { |n| puts n }

class Counter
  def initialize
    @n = 0
  end

  def bump
    @n += 1
  end
end
c = Counter.new
c.bump
c.bump
puts c.bump
