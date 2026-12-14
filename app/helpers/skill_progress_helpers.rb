module SkillProgressHelpers
  def level_data(level)
    {
      id: level.id,
      skill_id: level.skill_id,
      name: level.name,
      rank: level.rank,
      description: level.description,
      official: level.official
    }
  end

  def level_details(level)
    level_data(level).merge(
      skill_code: level.skill.code,
      skill_name: level.skill.name,
      skill_description: level.skill.description,
      framework_id: level.skill.skill_framework_id
    )
  end

  def requirement_data(requirement)
    level_details(requirement.skill_level)
  end

  def task_skill_progress(definition, task, evidence)
    mappings = definition.task_definition_skill_mappings
    mappings = mappings.preload(skill_level: :skill) unless mappings.loaded?
    {
      task_definition_id: definition.id,
      abbreviation: definition.abbreviation,
      name: definition.name,
      task_id: task&.id,
      status: task&.status&.to_s,
      skills: mappings.map { |row| requirement_data(row) },
      evidence: evidence.map do |row|
        requirement_data(row).merge(
          evidence_id: row.id,
          student_selected: !row.justification.nil?,
          submitted_at: row.submitted_at,
          endorsed_at: row.endorsed_at
        )
      end
    }
  end
end
