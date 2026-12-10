class ModuleTaskSync
  LOCAL_DEADLINE_STATUSES = %w[time_exceeded assess_in_portfolio].freeze

  def self.from_task!(source, submitted_at: nil)
    return if Thread.current[:module_task_sync_active]
    return unless source.shared_task || source.module_source?

    Thread.current[:module_task_sync_active] = true
    shared = source.shared_task || Task.find(source.id)
    return if LOCAL_DEADLINE_STATUSES.include?(source.status.to_s) && source.submission_date.blank?

    shared.with_lock do
      shared_status = LOCAL_DEADLINE_STATUSES.include?(source.status.to_s) ? TaskStatus.ready_for_feedback : source.task_status
      unless source.module_source?
        shared.submission_date = source.submission_date unless awaiting_feedback_for_existing_submission?(shared, shared_status)
        shared.assign_attributes(
          task_status: shared_status,
          completion_date: source.completion_date,
          quality_pts: source.quality_pts,
          assessment_date: source.assessment_date,
          times_assessed: source.times_assessed
        )
        shared.save!(validate: false)
      end

      shared.module_placements.where.not(id: source.id).find_each do |task|
        unless awaiting_feedback_for_existing_submission?(task, shared_status)
          task.submission_date = submitted_at || shared.submission_date
          task.task_status = status_for(task, shared_status)
        end
        task.completion_date = shared.completion_date
        task.quality_pts = shared.quality_pts
        task.assessment_date = source.assessment_date
        task.times_assessed = source.times_assessed
        task.save!(validate: false)
      end
    end
  ensure
    Thread.current[:module_task_sync_active] = false if shared
  end

  def self.awaiting_feedback_for_existing_submission?(task, status)
    status == TaskStatus.ready_for_feedback && task.ready_for_feedback? && task.submission_date.present?
  end
  private_class_method :awaiting_feedback_for_existing_submission?

  def self.status_for(task, shared_status)
    return shared_status unless shared_status == TaskStatus.ready_for_feedback
    return task.task_status || TaskStatus.not_started unless task.submission_open?(on: task.submission_date&.to_date || Date.current)

    submission_status_for(task)
  end

  def self.submission_status_for(task)
    return TaskStatus.ready_for_feedback if task.submission_date.blank? || task.submitted_before_due?

    if task.unit.mark_late_submissions_as_assess_in_portfolio || task.task_definition.assess_in_portfolio_only
      TaskStatus.assess_in_portfolio
    else
      TaskStatus.time_exceeded
    end
  end
end
