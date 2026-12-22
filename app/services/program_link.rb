class ProgramLink
  attr_reader :program, :child

  def self.same_semester(units, program)
    overlapping = units.where('start_date <= ? AND end_date >= ?', program.end_date, program.start_date)
    return overlapping unless program.teaching_period_id

    units.where(teaching_period_id: program.teaching_period_id).or(overlapping.where(teaching_period_id: nil))
  end

  def initialize(program, child)
    @program = program
    @child = child
  end

  def link!
    program.with_lock do
      child.lock!
      validate_units!
      check_conflicts!
      child.update!(program: program)
      ProgramSync.new(program, child).populate!
      child.projects.where(enrolled: true).find_each { |project| ProgramMembership.restore!(project) }
    end
  end

  def unlink!
    program.with_lock do
      child.lock!
      raise ActiveRecord::RecordNotFound unless child.program_id == program.id

      # Retain the ordinary Unit records, including staff and tutorial links.
      ProgramSyncLink.where(program: program, unit: child).delete_all
      child.update!(program: nil)
    end
  end

  private

  def validate_units!
    unless program.program_definition_id? && child.id != program.id &&
           !child.learning_module? && !child.program_definition_id? && !child.program_id?
      child.errors.add(:base, 'Select a teaching Unit that is not already linked to a Program.')
    end
    unless self.class.same_semester(Unit.where(id: child.id), program).exists?
      child.errors.add(:base, 'Choose a Unit in the same teaching period.')
    end
    raise ActiveRecord::RecordInvalid, child if child.errors.any?
  end

  def check_conflicts!
    { task_definitions: %i[name abbreviation], tutorials: [:abbreviation],
      tutorial_streams: %i[name abbreviation], group_sets: [:name] }.each do |association, keys|
      keys.each do |key|
        incoming = program.public_send(association).select(key)
        matches = child.public_send(association).where(key => incoming).pluck(key)
        next if matches.empty?

        child.errors.add(:base, "Rename conflicting #{association.to_s.humanize.downcase} (#{key}): #{matches.join(', ')}.")
      end
    end
    raise ActiveRecord::RecordInvalid, child if child.errors.any?
  end
end
