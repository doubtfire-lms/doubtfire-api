# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'
require 'zip'

class CalculateStudentWorkUsageJobTest < ActiveSupport::TestCase
  include ActiveSupport::Testing::TimeHelpers

  def test_archives_cached_usage_and_volume_statistics_at_scan_completion
    with_student_work do |root|
      File.binwrite(File.join(root, 'work.pdf'), 'submission')
      stat = Struct.new(:bytes_used, :bytes_available, :bytes_total).new(600, 300, 1000)
      read_stat = lambda do |path|
        assert_equal root, path
        stat
      end

      travel_to(Time.utc(2026, 12, 13, 2, 3, 4)) do
        cached = Sys::Filesystem.stub(:stat, read_stat) { perform_and_read_cache }
        snapshots = read_snapshots(root)
        assert_equal 1, snapshots.size
        assert_match(/\Astudent-work-2026-12-13T020304Z-\h+\.json\z/, snapshots.keys.first)

        snapshot = snapshots.values.first
        assert_equal cached, snapshot.except('filesystem')
        assert_equal Time.current.iso8601, snapshot['calculatedAt']
        assert_equal 0, snapshot['durationSeconds']
        assert_equal 1, snapshot['fileCount']
        assert_equal({ 'usedBytes' => 600, 'availableBytes' => 300, 'totalBytes' => 1000 }, snapshot['filesystem'])
      end
    end
  end

  def test_reruns_keep_previous_snapshots_in_the_same_zip
    with_student_work do |root|
      freeze_time { 2.times { perform_and_read_cache } }

      snapshots = read_snapshots(root)
      assert_equal [0, 1], snapshots.values.pluck('fileCount').sort
    end
  end

  def test_keeps_usage_when_volume_statistics_are_unavailable
    with_student_work do |root|
      Sys::Filesystem.stub(:stat, ->(_path) { raise Sys::Filesystem::Error }) { perform_and_read_cache }

      snapshot = read_snapshots(root).values.first
      assert_nil snapshot.fetch('filesystem')
      assert_equal 1, snapshot['directoryCount']
    end
  end

  def test_archives_a_completed_scan_even_if_redis_fails
    with_student_work do |root|
      Sidekiq.stub(:redis, -> { raise IOError }) do
        assert_raises(IOError) { CalculateStudentWorkUsageJob.new.perform }
      end

      snapshot = read_snapshots(root).values.first
      assert_equal 1, snapshot['directoryCount']
    end
  end

  private

  def with_student_work(&block)
    Dir.mktmpdir('student-work-usage') do |root|
      Doubtfire::Application.config.stub(:student_work_dir, root) { block.call(root) }
    end
  end

  def perform_and_read_cache
    redis = Minitest::Mock.new
    cached = nil
    redis.expect(:set, 'OK') do |key, json|
      cached = JSON.parse(json)
      key == CalculateStudentWorkUsageJob::CACHE_KEY
    end
    Sidekiq.stub(:redis, nil, redis) { CalculateStudentWorkUsageJob.new.perform }
    redis.verify
    cached
  end

  def read_snapshots(root)
    directory = File.join(root, 'file-system-stats')
    assert_equal ['student-work-usage.zip'], Dir.children(directory)
    Zip::File.open(File.join(directory, 'student-work-usage.zip')) do |zip|
      zip.entries.to_h { |entry| [entry.name, JSON.parse(zip.read(entry))] }
    end
  end
end
