# frozen_string_literal: true

require 'test_helper'
class TiiCheckProgressJobTest < ActiveSupport::TestCase

  def test_jobs_are_scheduled
    schedule = YAML.load_file(Rails.root.join('config/schedule.yml'))
    Sidekiq::Cron::Job.destroy_all!
    Sidekiq::Cron::Job.load_from_hash!(schedule)
    cron_jobs = Sidekiq::Cron::Job.all

    scheduled_jobs = [
      TiiRegisterWebHookJob,
      TiiCheckProgressJob,
      ClearAccessTokensJob,
      RefreshModerationFeedbackTimestampsJob,
      RefreshTaskTurnaroundJob,
      RefreshTaWorkloadJob,
      AggregateTaskCompletionStatsJob,
      PollCommunicationSetSchedulesJob,
      NotifyDiscussTimeoutJob,
      NotifyTaskDeadlinesJob,
      NotifyFeedbackWarningsJob,
      ReconcileModuleTaskLinksJob,
      CreateWeeklySummaryNotificationsJob,
      PollNotificationDigestsJob,
      PruneNotificationsJob,
      CalculateStudentWorkUsageJob,
      SyncLmsIntegrationsJob
    ]
    assert_equal scheduled_jobs.size, cron_jobs.size, cron_jobs.map(&:name)
    assert_equal schedule.keys.sort, cron_jobs.map(&:name).sort
    assert_equal scheduled_jobs.map(&:name).sort, schedule.values.map { |job| job.fetch('class') }.sort
    schedule.each do |name, job|
      assert_equal 'parallel', job.fetch('queue'), name
    end
  end

end
