# frozen_string_literal: true

namespace :db do
  desc 'Seed (or refresh) the Bachelor of IT courses and unit definitions from lib/assets/courses/bit_course_design.json'
  task seed_bit_courses: [:skip_prod, :environment] do
    design_path = Rails.root.join('lib/assets/courses/bit_course_design.json')
    abort "BIT course design file is missing at #{design_path}." unless design_path.file?

    data = JSON.parse(design_path.read)
    framework = SkillFramework.find_by(code: 'SFIA', version: 'Version 9')
    abort 'SFIA Version 9 is missing; run rails db:seed_sfia first.' unless framework

    skills = framework.skills.includes(:skill_levels).index_by(&:code)
    levels_by_skill = skills.transform_values { |skill| skill.skill_levels.index_by(&:rank) }
    unit_levels = {}
    created_levels = 0

    ActiveRecord::Base.transaction do
      definitions = data['unit_definitions'].to_h do |item|
        definition = UnitDefinition.find_or_initialize_by(code: item['code'], version: data['version'])
        definition.update!(name: item['name'], description: item['description'])
        definition.unit_definition_skill_requirements.destroy_all
        unit_levels[item['code']] = item['skills'].map do |code, rank|
          skill = skills.fetch(code)
          levels = levels_by_skill.fetch(code)
          # Keep the exact design rank, even when SFIA only defines higher levels.
          unless levels.key?(rank)
            levels[rank] = skill.skill_levels.create!(rank: rank, name: "Level #{rank}", description: '', official: false)
            created_levels += 1
          end
          level = levels.fetch(rank)
          definition.unit_definition_skill_requirements.create!(skill: skill, skill_level: level)
          level
        end
        [item['code'], definition]
      end

      data['courses'].each do |item|
        course = Course.find_or_initialize_by(code: item['code'], version: data['version'])
        course.update!(name: item['name'], kind: item['kind'])
        course.skill_frameworks = [framework]
        course.unit_definitions = item['units'].map { |code| definitions.fetch(code) }

        course.course_unit_groups.destroy_all
        item.fetch('unit_groups', []).each_with_index do |entry, position|
          group = course.course_unit_groups.create!(name: entry['name'], min_units: entry['min_units'], position: position)
          ids = entry['units'].map { |code| definitions.fetch(code).id }
          course.course_unit_definitions.where(unit_definition_id: ids).find_each { |row| row.update!(course_unit_group: group) }
        end

        # Reuse the highest level required by a unit, including unofficial levels.
        targets = item['units'].flat_map { |code| unit_levels.fetch(code) }.group_by(&:skill_id)
        course.course_skill_requirements.destroy_all
        targets.each_value do |levels|
          level = levels.max_by(&:rank)
          course.course_skill_requirements.create!(skill: level.skill, skill_level: level)
        end
      end
    end

    puts "Seeded #{data['courses'].size} courses and #{unit_levels.size} unit definitions (version #{data['version']})"
    puts "Created #{created_levels} unofficial skill levels" if created_levels.positive?
  end
end
