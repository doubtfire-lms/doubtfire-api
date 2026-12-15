class PollCommunicationSetSchedulesJob
  include Sidekiq::Job

  sidekiq_options queue: 'parallel',
                  lock: :until_executed,
                  lock_args_method: ->(_args) { ['poll-communication-set-schedules'] },
                  on_conflict: :reject,
                  retry: 1

  def perform
    CommunicationSetSchedule
      .active
      .with_active_unit
      .due(Time.zone.now)
      .select(:id)
      .find_each do |schedule|
        ExecuteCommunicationSetScheduleJob.perform_async(schedule.id)
      end
  end
end
