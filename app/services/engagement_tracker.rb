class EngagementTracker
  DISCUSSION_DEBOUNCE = 15.minutes

  def self.record_attendance(user:, project:, occurred_at: Time.zone.now)
    schedule = current_tutorial_schedule(project, occurred_at)
    return unless schedule

    record_engagement(
      user: user,
      project: project,
      engagement_type: 'Attendance',
      note: 'Attended tutorial and QR scanned.',
      window: schedule.starts_at...schedule.ends_at,
      occurred_at: occurred_at
    )
  end

  def self.record_class_discussion(user:, project:, task_status_updates:, occurred_at: Time.zone.now)
    timing = current_tutorial_schedule(project, occurred_at) ? 'during tutorial' : 'outside of tutorial'
    note = if task_status_updates.any?
             status_update_note(timing, task_status_updates)
           else
             "Class discussion #{timing}; no task statuses were updated."
           end

    record_engagement(
      user: user,
      project: project,
      engagement_type: 'Discussion',
      note: note,
      window: (occurred_at - DISCUSSION_DEBOUNCE)..occurred_at,
      occurred_at: occurred_at
    ) do |recent_engagement|
      merge_status_updates!(recent_engagement, timing, task_status_updates)
    end
  end

  def self.record_engagement(user:, project:, engagement_type:, note:, window:, occurred_at:)
    project.with_lock do
      recent_engagement = recently_recorded(project, engagement_type, window)
      if recent_engagement
        yield recent_engagement if block_given?
        return
      end

      project.engagements.create!(
        user: user,
        engagement_type: engagement_type,
        note: note,
        occurred_at: occurred_at
      )
    end
  end

  def self.recently_recorded(project, engagement_type, window)
    project.engagements
           .where('LOWER(engagement_type) = ?', engagement_type.downcase)
           .where(occurred_at: window)
           .order(occurred_at: :desc)
           .first
  end

  def self.status_update_note(timing, task_status_updates)
    ["Updated task statuses #{timing}.", *status_update_sentences(task_status_updates)].join(' ')
  end

  def self.status_update_sentences(task_status_updates)
    task_status_updates.map do |update|
      "#{update[:task]}: #{update[:from]} → #{update[:to]}."
    end
  end

  def self.merge_status_updates!(engagement, timing, task_status_updates)
    updates = status_update_sentences(task_status_updates)
    return if updates.empty?

    if engagement.note.include?('no task statuses were updated')
      engagement.update!(note: status_update_note(timing, task_status_updates))
      return
    end

    new_updates = updates.reject { |update| engagement.note.include?(update) }
    engagement.update!(note: "#{engagement.note} #{new_updates.join(' ')}") if new_updates.any?
  end

  def self.current_tutorial_schedule(project, occurred_at)
    project.tutorial_enrolments.includes(tutorial: :campus).find_each do |enrolment|
      schedule = TutorialTimetable::Schedule.new(enrolment.tutorial, now: occurred_at)
      return schedule if schedule.in_progress?
    end
    nil
  end

  private_class_method :record_engagement,
                       :recently_recorded,
                       :status_update_note,
                       :status_update_sentences,
                       :merge_status_updates!,
                       :current_tutorial_schedule
end
