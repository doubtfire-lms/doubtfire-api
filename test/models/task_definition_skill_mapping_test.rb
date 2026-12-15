require 'test_helper'

class TaskDefinitionSkillMappingTest < ActiveSupport::TestCase
  def test_rollover_keeps_the_unit_definition_and_copies_only_active_task_skill_mappings
    unit = FactoryBot.create(:unit, teaching_period: TeachingPeriod.find(3), with_students: false, task_count: 1)
    definition = UnitDefinition.create!(code: unit.code, name: unit.name, version: 'rollover-test')
    unit.update!(unit_definition: definition)
    framework = SkillFramework.create!(code: 'ROLL', name: 'Rollover framework', version: '1')
    retired_framework = SkillFramework.create!(code: 'OLD', name: 'Retired framework', version: '1')
    skill = framework.skills.create!(code: 'PROG', name: 'Programming')
    archived_skill = framework.skills.create!(code: 'DESN', name: 'Design')
    retired_framework_skill = retired_framework.skills.create!(code: 'PROG', name: 'Programming')
    task_definition = unit.task_definitions.first
    mappings = [skill, archived_skill, retired_framework_skill].map do |mapped_skill|
      level = mapped_skill.skill_levels.create!(name: 'Level 2', rank: 2)
      task_definition.task_definition_skill_mappings.create!(skill: mapped_skill, skill_level: level)
    end
    archived_skill.update!(archived: true)
    retired_framework.update!(archived: true)

    rolled = unit.rollover TeachingPeriod.find(2), nil, nil, nil

    assert_equal definition, rolled.unit_definition
    rolled_task = rolled.task_definitions.find_by!(abbreviation: task_definition.abbreviation)
    assert_equal [mappings.first.skill_level_id], rolled_task.task_definition_skill_mappings.pluck(:skill_level_id)
    assert_equal mappings.map(&:id).sort, task_definition.task_definition_skill_mappings.reload.ids.sort
  ensure
    rolled&.destroy
    unit&.destroy
  end
end
