class ModuleTaskSync
  LOCAL_DEADLINE_STATUSES = %w[time_exceeded assess_in_portfolio].freeze
  PROGRESS_FIELDS = %i[completion_date quality_pts assessment_date times_assessed].freeze
  READ_ONLY_MESSAGE = 'This learning module task belongs to a past or withdrawn enrolment.'.freeze

  def self.from_task!(source, submitted_at: nil)
    return unless source.shared_task || source.module_source?
    return if source.historical_module_task?

    return if LOCAL_DEADLINE_STATUSES.include?(source.status.to_s) && source.submission_date.blank?

    shared = source.shared_task || Task.find(source.id)
    shared.with_lock do
      shared_status = LOCAL_DEADLINE_STATUSES.include?(source.status.to_s) ? TaskStatus.ready_for_feedback : source.task_status
      unless source.module_source?
        shared.submission_date = source.submission_date unless awaiting_feedback_for_existing_submission?(shared, shared_status)
        shared.assign_attributes(source.slice(*PROGRESS_FIELDS).merge(task_status: shared_status))
        persist_progress!(shared)
      end

      capture_inactive!(shared)
      shared.module_placements.where.not(id: source.id).where(module_progress_frozen_at: nil).find_each do |task|
        apply_progress!(task, shared, submitted_at: submitted_at)
      end
    end
  end

  # Only the initiating task publishes progress and endorses skills. Keep the
  # local effects of a status change on each freshly loaded mirror.
  def self.persist_progress!(task)
    return unless task.has_changes_to_save?

    status_changed = task.will_save_change_to_task_status_id?
    task.set_discuss_timeout_tracking if status_changed
    changes = task.changes_to_save.transform_values(&:last)
    written = task.update_columns(changes.merge(updated_at: Time.current)) # rubocop:disable Rails/SkipsModelValidations
    raise ActiveRecord::RecordNotSaved.new('Could not save module progress', task) unless written

    return unless status_changed

    task.update_task_stats unless task.module_source?
    ActiveRecord.after_all_transactions_commit { task.broadcast_status_change }
  end
  private_class_method :persist_progress!

  # Called under the shared task lock before its evidence changes. A closed placement
  # only needs its own copy once the shared work diverges, even if it had no claims.
  def self.capture_inactive!(shared)
    live_projects = Project.active_for_modules.where(user_id: shared.project.user_id)
    inactive = shared.module_placements.where(module_progress_frozen_at: nil).where.not(project_id: live_projects.select(:id))
    evidence = shared.skill_evidences.current
    inactive.find_each do |task|
      evidence.each do |row|
        snapshot = row.dup
        snapshot.task = task
        snapshot.save!
      end
      task.update_column(:module_progress_frozen_at, Time.current) # rubocop:disable Rails/SkipsModelValidations
    end
  end

  def self.resume_unit!(unit)
    placements = unit.task_definitions.where.not(module_task_definition_id: nil)
    return unless placements.exists?

    resume_frozen_tasks!(unit.tasks.where(projects: { enrolled: true }))
    ModuleTaskPlacement.enqueue_backfills(unit, placements.ids)
  end

  def self.resume_frozen_tasks!(tasks)
    tasks.where.not(shared_task_id: nil).where.not(module_progress_frozen_at: nil).find_each do |task|
      resume!(task)
    end
  end

  def self.resume!(task)
    shared = task.shared_task
    shared.with_lock do
      task.lock!
      next unless task.module_progress_frozen_at && task.project.module_progress_active?

      task.skill_evidences.delete_all
      task.module_progress_frozen_at = nil
      task.file_uploaded_at = shared.file_uploaded_at
      apply_progress!(task, shared, resuming: true)
    end
    task
  end

  def self.apply_progress!(task, shared, submitted_at: nil, resuming: false)
    if resuming || !awaiting_feedback_for_existing_submission?(task, shared.task_status)
      task.submission_date = submitted_at || shared.submission_date
      task.task_status = status_for(task, shared.task_status)
    end
    task.assign_attributes(shared.slice(*PROGRESS_FIELDS))
    persist_progress!(task)
  end
  private_class_method :apply_progress!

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
