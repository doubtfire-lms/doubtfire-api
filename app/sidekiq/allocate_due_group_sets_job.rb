#
# Allocates preferential group sets once their preference deadline has passed,
# then keeps placing late enrolments once their own preference window closes.
#
class AllocateDueGroupSetsJob
  include Sidekiq::Job

  sidekiq_options queue: 'parallel',
                  lock: :until_executed,
                  lock_args_method: ->(_args) { ['allocate-due-group-sets'] },
                  on_conflict: :reject,
                  retry: 1

  def perform
    preferential_sets.where(allocated_at: nil)
                     .where('group_sets.preferences_due_at <= ?', Time.zone.now)
                     .find_each do |group_set|
      safely(group_set) { GroupAllocationRunner.new(group_set).run! }
    end

    preferential_sets.where.not(allocated_at: nil).find_each do |group_set|
      safely(group_set) { GroupAllocationRunner.new(group_set).place_late_students! }
    end
  end

  private

  def preferential_sets
    GroupSet.preferential.joins(:unit).where(units: { active: true })
  end

  # One group set failing must not stop the others
  def safely(group_set)
    yield
  rescue GroupAllocationRunner::AlreadyAllocated
    nil
  rescue StandardError => e
    Rails.logger.error "Unable to allocate group set #{group_set.id}: #{e.message}"
  end
end
