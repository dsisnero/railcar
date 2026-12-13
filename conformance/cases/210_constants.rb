# Constants, class variables, nested data.
module Config
  DEFAULTS = { retries: 3, timeout: 30 }
  LEVELS = %w[debug info warn error]

  def self.get(key)
    DEFAULTS[key]
  end
end

puts Config::DEFAULTS.inspect
puts Config.get(:retries)
puts Config::LEVELS.first
puts Config::LEVELS.length

class Registry
  @@count = 0
  ITEMS = []

  def self.register(item)
    @@count += 1
    ITEMS << item
    self
  end

  def self.count
    @@count
  end
end

Registry.register(:a).register(:b)
puts Registry.count
puts Registry::ITEMS.inspect

data = {
  users: [
    { name: "Ada", tags: %w[admin dev] },
    { name: "Bob", tags: %w[dev] },
  ],
  total: 2,
}

puts data[:users].map { |u| u[:name] }.inspect
puts data[:users].flat_map { |u| u[:tags] }.uniq.sort.inspect
puts data.dig(:users, 0, :tags, 0)
puts data[:total]

nested = [[1, [2, [3, [4]]]]]
puts nested.flatten.inspect
puts nested.flatten.sum
puts [[1, 2], [3, 4]].to_h.inspect
puts [1, [2, 3]].hash.class

matrix = [[1, 2], [3, 4]]
puts matrix.map { |row| row.sum }.inspect
puts matrix.transpose.inspect
puts matrix.flatten.each_slice(2).to_a.inspect
