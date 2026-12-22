class ProgramDefinition < ApplicationRecord
  has_many :programs, class_name: 'Unit', dependent: :restrict_with_error, inverse_of: :program_definition
  has_many :program_group_assignments, dependent: :restrict_with_error

  validates :name, presence: true
end
