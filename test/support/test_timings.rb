# frozen_string_literal: true

require 'json'

# Opt-in per-file timings for CI sharding. A focused run should never replace
# the checked-in weights, so always write to tmp.
class TestTimings < Minitest::AbstractReporter
  def self.minitest_plugin_init(_options)
    Minitest.reporter << new
  end

  def start
    @seconds = Hash.new(0.0)
  end

  def record(result)
    file = result.source_location.first.delete_prefix("#{Rails.root}/")
    @seconds[file] += result.time if file.start_with?('test/')
  end

  def report
    timings = @seconds.sort.to_h.transform_values { |seconds| seconds.round(3) }
    File.write(Rails.root.join('tmp/test_timings.json'), JSON.pretty_generate(timings) + "\n")
  end
end

Minitest.register_plugin(TestTimings)
