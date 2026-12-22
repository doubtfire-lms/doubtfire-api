# frozen_string_literal: true

require 'json'

index, count = ARGV.map { |arg| Integer(arg, 10) }
abort 'Usage: ruby script/test_shard.rb INDEX COUNT (zero-based)' unless count && index.between?(0, count - 1)

# Always discover tests from disk. Give a new file the median runtime until
# the next full-suite timing refresh.
seconds = JSON.parse(File.read('test/test_timings.json'))
seconds.default = seconds.values.sort[seconds.size / 2] || 1.0
files = Dir['test/**/*_test.rb'].sort_by { |file| [-seconds[file], file] }

# Assign the longest remaining file to the lightest shard. Stable ties keep
# the independently running CI jobs in agreement.
loads = Array.new(count, 0.0)
selected = files.select do |file|
  shard = loads.each_index.min_by { |i| loads[i] }
  loads[shard] += seconds[file]
  shard == index
end

abort 'Refusing to run an empty shard' if selected.empty?
puts selected.sort
