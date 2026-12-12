require 'test_helper'
require 'rake'
require 'tmpdir'

class SeedBitCoursesTest < ActiveSupport::TestCase
  def test_missing_ranks_are_unofficial_and_reused_by_units_courses_and_repeat_imports
    Rails.application.load_tasks unless Rake::Task.task_defined?('db:seed_bit_courses')
    framework = SkillFramework.find_or_create_by!(code: 'SFIA', version: 'Version 9') { |record| record.name = 'SFIA' }
    skill = framework.skills.create!(code: 'BIT_TEST', name: 'Test skill')
    official = skill.skill_levels.create!(rank: 4, name: 'Official level', official: true)

    seed_courses

    levels = skill.skill_levels.reload.index_by(&:rank)
    assert_equal [2, 3, 4], levels.keys.sort
    assert_not levels.fetch(2).official?
    assert_not levels.fetch(3).official?
    assert official.reload.official?
    assert_equal 'Official level', official.name
    course = Course.find_by!(code: 'BIT', version: 'seed-test')
    assert_equal levels.fetch(3), course.course_skill_requirements.sole.skill_level
    unit_levels = course.unit_definitions.order(:code).map { |unit| unit.unit_definition_skill_requirements.sole.skill_level }
    assert_equal levels.values_at(2, 3, 3), unit_levels

    seed_courses

    assert_equal levels.values.map(&:id).sort, skill.skill_levels.reload.map(&:id).sort
    assert_equal levels.fetch(3), course.reload.course_skill_requirements.sole.skill_level
  end

  private

  def seed_courses
    units = [2, 3, 3].each_with_index.map do |rank, index|
      { code: "TEST#{index}", name: "Unit #{index}", skills: { 'BIT_TEST' => rank } }
    end
    course = { code: 'BIT', name: 'Bachelor of IT', kind: 'degree', units: units.pluck(:code) }
    Dir.mktmpdir do |directory|
      root = Pathname.new(directory)
      design = root.join('lib/assets/courses/bit_course_design.json')
      design.dirname.mkpath
      design.write({ version: 'seed-test', unit_definitions: units, courses: [course] }.to_json)
      task = Rake::Task['db:seed_bit_courses']
      task.reenable
      Rails.stub(:root, root) { capture_io { task.invoke } }
    end
  end
end
