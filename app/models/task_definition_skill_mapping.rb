class TaskDefinitionSkillMapping < ApplicationRecord
  include ProgramRecord

  belongs_to :task_definition
  belongs_to :skill
  belongs_to :skill_level

  validates :skill_id, uniqueness: { scope: :task_definition_id }
  validate :level_matches_skill
  validate :mapping_owned_by_source

  private

  def mapping_owned_by_source
    errors.add(:task_definition, 'must be the source task in the learning module') if task_definition&.module_task_definition_id?
  end

  def level_matches_skill
    errors.add(:skill_level, 'must belong to the selected skill') if skill_level && skill && skill_level.skill_id != skill_id
  end
end
