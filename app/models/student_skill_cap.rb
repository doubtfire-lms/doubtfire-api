class StudentSkillCap < ApplicationRecord
  belongs_to :curriculum, polymorphic: true
  belongs_to :skill

  validates :curriculum_type, inclusion: { in: %w[Course UnitDefinition] }
  validates :skill_id, uniqueness: { scope: [:curriculum_type, :curriculum_id] }
  validates :cap, numericality: { only_integer: true, greater_than: 0 }
end
