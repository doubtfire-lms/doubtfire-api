# frozen_string_literal: true

class ModulePlacementJobLock < SidekiqUniqueJobs::Lock::UntilExecuted
  def execute
    executed = locksmith.execute do
      yield
      unlock_and_callback
    end
    reflect(:execution_failed, item) unless executed
  end
end
