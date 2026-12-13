# Method signatures: defaults, keywords, splats, blocks.
def plain(a, b)
  a + b
end
puts plain(1, 2)

def with_default(a, b = 10)
  a + b
end
puts with_default(1)
puts with_default(1, 2)

def with_kw(name:, greeting: "Hello")
  "#{greeting}, #{name}!"
end
puts with_kw(name: "Ada")
puts with_kw(name: "Ada", greeting: "Hi")

def with_splat(*args)
  args.sum
end
puts with_splat
puts with_splat(1, 2, 3)

def with_mixed(a, *rest, z)
  "#{a} #{rest.inspect} #{z}"
end
puts with_mixed(1, 2, 3, 4)

def with_kwrest(**opts)
  opts.sort.inspect
end
puts with_kwrest(b: 2, a: 1)

def with_block
  return "no block" unless block_given?
  yield 21
end
puts with_block
puts with_block { |n| n * 2 }

def with_block_arg(&blk)
  blk.call(10)
end
puts with_block_arg { |n| n + 5 }

def multi_return
  [1, 2]
end
a, b = multi_return
puts "#{a} #{b}"

def fact(n)
  n <= 1 ? 1 : n * fact(n - 1)
end
puts fact(5)

def apply_twice(v)
  yield(yield(v))
end
puts apply_twice(3) { |n| n + 1 }

def typed_default(a, b = [])
  b << a
  b
end
puts typed_default(1).inspect
puts typed_default(2).inspect
