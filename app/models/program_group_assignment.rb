class ProgramGroupAssignment < ApplicationRecord
  belongs_to :program_definition
  belongs_to :program, class_name: 'Unit'
  belongs_to :user

  # One choice per student, semester and global set. Older offerings remain
  # available after withdrawal, a gap in enrolment or a child unlink.
  def self.latest(program, user, set_key)
    scope = where(program_definition_id: program.program_definition_id, user: user, set_key: set_key)
    scope.find_by(program: program) ||
      scope.joins(:program).where('units.start_date < ?', program.start_date)
           .order('units.start_date DESC', id: :desc).first
  end
end
