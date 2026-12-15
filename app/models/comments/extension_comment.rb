class ExtensionComment < TaskComment
  belongs_to :assessor, class_name: 'User', optional: true

  def serialize(user)
    json = super(user)
    json[:granted] = extension_granted
    json[:assessed] = date_extension_assessed.present?
    json[:date_assessed] = date_extension_assessed
    json[:weeks_requested] = extension_weeks
    json[:extension_response] = extension_response
    json[:task_status] = teaching_task&.status || task.status
    json
  end

  def assessed?
    self.date_extension_assessed.present?
  end

  # Make sure we can access super's version of mark_as_read for assess extension
  alias :super_mark_as_read :mark_as_read

  # Do not let the recipient tutor mark the request as read before assessing it.
  def mark_as_read(user)
    super if assessed? || user == project.student || user != recipient
  end

  def assess_extension(user, granted, automatic = false)
    if self.assessed?
      self.errors[:extension] << 'has already been assessed'
      return false
    end

    placement = teaching_task
    unless placement
      errors.add(:extension, 'belongs to a removed unit task')
      return false
    end

    self.assessor = user
    self.date_extension_assessed = Time.zone.now
    self.extension_granted = granted && placement.can_apply_for_extension?

    if self.extension_granted
      placement.grant_extension(user, extension_weeks)
      if automatic
        self.extension_response = "Time extended to #{placement.due_date.strftime('%a %b %e')}"
      else
        self.extension_response = "Extension granted to #{placement.due_date.strftime('%a %b %e')}"
      end
    elsif !placement.can_apply_for_extension? && granted
      self.extension_response = "Extension cannot be granted as deadline has been reached"
      errors[:extension] << 'cannot be granted as deadline has been reached'
    else
      self.extension_response = "Extension rejected"
    end

    # Now make sure to read it by the main tutor - even if assessed by someone else
    super_mark_as_read(placement.tutor)
    save!
  end
end
