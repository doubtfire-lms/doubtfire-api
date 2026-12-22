# Configuration copied into a child stays an ordinary Unit record. Changes
# travel down in the source transaction, including CSV imports.
module ProgramRecord
  extend ActiveSupport::Concern

  included do
    before_save :check_program_changes
    after_save :publish_program_changes
    before_destroy :remove_program_copies, prepend: true
  end

  def program_owner
    case self
    when Group then group_set&.unit
    when *ProgramSync::TASK_COMPONENTS then task_definition&.unit
    else unit
    end
  end

  def inherited_from_program?
    program_owner&.program_id? && ProgramSyncLink.for_copy(self).present?
  end

  def reject_program_change!(message = 'This record is managed by the Program.')
    errors.add(:base, message)
    raise ActiveRecord::RecordInvalid, self
  end

  private

  def check_program_changes
    return if ProgramSyncContext.copying || !program_owner&.program_id?

    if new_record?
      reject_program_change! if is_a?(Group) && group_set.inherited_from_program?
      reject_program_change! if ProgramSync.component?(self) && task_definition&.inherited_from_program?
      if is_a?(UnitContentLink) && context_type.start_with?('task_definition') && unit.task_definitions.find_by(abbreviation: context_key)&.inherited_from_program?
        reject_program_change!
      end
      return
    end

    link = ProgramSyncLink.for_copy(self)
    return unless link
    return if is_a?(TaskDefinition) && (changes.keys - %w[tutorial_stream_id updated_at]).empty?

    if is_a?(UnitRole)
      ProgramSync.check_staff_change!(self, link)
    elsif has_changes_to_save?
      reject_program_change!
    end
  end

  def publish_program_changes
    return if ProgramSyncContext.copying || !program_owner&.program_definition_id?

    ProgramSync.publish!(self)
  end

  def remove_program_copies
    if ProgramSyncContext.copying
      # A copy's dependents are destroyed before their sources in the same transaction.
      ProgramSyncLink.where(record_type: self.class.name, copy_id: id).delete_all
      return
    end

    reject_program_change! if inherited_from_program?
    ProgramSync.remove!(self) if program_owner&.program_definition_id?
  end
end
