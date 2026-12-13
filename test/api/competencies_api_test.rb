require 'test_helper'

class CompetenciesApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  def test_admin_can_build_a_framework_skill_and_level_catalog
    add_auth_header_for(user: FactoryBot.create(:user, :admin))

    post_json '/api/skill_frameworks', { skill_framework: { code: 'TESTSFIA', name: 'Test SFIA', version: '9-test' } }
    assert_equal 201, last_response.status, last_response_body
    framework_id = last_response_body.fetch('id')

    post_json "/api/skill_frameworks/#{framework_id}/skills", { skill: { code: 'PROG', name: 'Programming' } }
    assert_equal 201, last_response.status, last_response_body
    skill_id = last_response_body.fetch('id')

    post_json "/api/skills/#{skill_id}/levels", { skill_level: { name: 'Level 2', rank: 2, description: 'Applies programming skills' } }
    assert_equal 201, last_response.status, last_response_body
    assert_equal skill_id, last_response_body.fetch('skill_id')
    assert_equal false, last_response_body.fetch('official')
    level_id = last_response_body.fetch('id')

    put_json "/api/skill_levels/#{level_id}", { skill_level: { official: true } }
    assert_equal 200, last_response.status, last_response_body
    assert_equal true, last_response_body.fetch('official')
    assert SkillLevel.find(level_id).official?

    get '/api/skill_frameworks'
    framework = last_response_body.find { |item| item.fetch('id') == framework_id }
    ranks = framework.fetch('skills').first.fetch('levels').map { |level| level.fetch('rank') }
    assert_equal [2], ranks
  end

  def test_skill_level_rank_cannot_change_after_creation
    add_auth_header_for(user: FactoryBot.create(:user, :admin))
    framework = SkillFramework.create!(code: 'KITES', name: 'Kite Workshop', version: 'v1')
    skill = framework.skills.create!(code: 'GLIDE', name: 'Kite Tuning')
    level = skill.skill_levels.create!(name: 'Ground practice', rank: 2)
    evidence = add_evidence(FactoryBot.create(:project), level, endorsed_at: Time.zone.now)
    path = "/api/skill_levels/#{level.id}"

    put_json path, { skill_level: { rank: 3, name: 'Crosswind practice' } }

    assert_equal 422, last_response.status, last_response_body
    assert_includes last_response_body.fetch('error'), 'Rank cannot change after a level is created'
    assert_equal 2, evidence.reload.skill_level.rank
    assert_equal 'Ground practice', level.reload.name

    put_json path, { skill_level: { rank: 2, name: 'Ground handling', description: 'Check the bridle' } }

    assert_equal 200, last_response.status, last_response_body
    assert_equal ['Ground handling', 'Check the bridle', 2], level.reload.attributes.values_at('name', 'description', 'rank')
  end

  def test_group_positions_are_unique_within_a_course
    add_auth_header_for(user: FactoryBot.create(:user, :admin))
    course = Course.create!(code: 'MIST', version: 'v1', kind: 'degree', name: 'Mist School')
    course.course_unit_groups.create!(name: 'Spray', position: 0)
    group = course.course_unit_groups.create!(name: 'Steam', position: 1)

    put_json "/api/courses/#{course.id}/unit_groups/#{group.id}", { unit_group: { position: 0 } }

    assert_equal 422, last_response.status, last_response_body
    assert_includes last_response_body.fetch('error'), 'Position has already been taken'
    assert_equal 1, group.reload.position

    duplicate = course.course_unit_groups.build(name: 'Rain', position: 0)
    assert_raises(ActiveRecord::RecordNotUnique) { duplicate.save!(validate: false) }
  end

  def test_student_cannot_create_a_framework
    add_auth_header_for(user: FactoryBot.create(:user, :student))

    post_json '/api/skill_frameworks', { skill_framework: { code: 'UNAUTH', name: 'Unauthorised framework', version: '1' } }

    assert_equal 403, last_response.status
    assert_not SkillFramework.exists?(code: 'UNAUTH', version: '1')
  end

  def test_assigning_a_unit_definition_persists_after_reloading_the_offering
    unit = FactoryBot.create(:unit, with_students: false, task_count: 0, outcome_count: 0)
    legacy = UnitDefinition.create!(code: unit.code, name: unit.name, version: 'legacy')
    target = UnitDefinition.create!(code: unit.code, name: 'Cloud Origami: Folding Fog', version: '2027-S1')
    unit.update!(unit_definition: legacy)
    another_offering = FactoryBot.create(:unit, code: unit.code, unit_definition: target,
                                                with_students: false, task_count: 0, outcome_count: 0)
    add_auth_header_for(user: FactoryBot.create(:user, :admin))

    put_json "/api/units/#{unit.id}/unit_definition", { unit_definition_id: target.id }

    assert_equal 200, last_response.status, last_response_body
    assert_equal target.id, last_response_body.fetch('unit_definition_id')
    assert_equal target.name, last_response_body.fetch('name')
    assert_equal target.name, last_response_body.fetch('description')
    assert_equal target.id, unit.reload.unit_definition_id
    assert_equal target.name, unit.name
    assert_equal target.name, unit.description
    assert_equal target.id, another_offering.reload.unit_definition_id

    get "/api/units/#{unit.id}/unit_definition"
    assert_equal target.id, last_response_body.fetch('unit_definition_id')
  end

  def test_linked_unit_details_follow_definition_edits_and_remain_after_unlinking
    unit = FactoryBot.create(:unit, with_students: false, task_count: 0, outcome_count: 0)
    definition = UnitDefinition.create!(code: unit.code, name: 'Original name',
                                        description: 'Original description', version: '2027-S1')
    unit.update!(unit_definition: definition)
    add_auth_header_for(user: FactoryBot.create(:user, :admin))

    put_json "/api/unit_definitions/#{definition.id}", {
      unit_definition: { name: 'Updated name', description: 'Updated description' }
    }

    assert_equal 200, last_response.status, last_response_body
    assert_equal 'Updated name', unit.reload.name
    assert_equal 'Updated description', unit.description

    unit.update!(code: 'STALE100', name: 'Stale name', description: 'Stale description')
    assert_equal definition.code, unit.reload.code
    assert_equal 'Updated name', unit.reload.name
    assert_equal 'Updated description', unit.description

    delete "/api/units/#{unit.id}/unit_definition"

    assert_equal 200, last_response.status, last_response_body
    assert_nil unit.reload.unit_definition_id
    assert_equal 'Updated name', unit.name
    assert_equal 'Updated description', unit.description
  end

  def test_user_skill_progress_groups_current_evidence_by_offering_and_level
    student = FactoryBot.create(:user, :student)
    current = FactoryBot.create(:project, user: student)
    definition = UnitDefinition.create!(code: current.unit.code, name: current.unit.name, version: '1')
    current.unit.update!(unit_definition: definition)
    previous = FactoryBot.create(:unit, code: definition.code, unit_definition: definition,
                                        with_students: false, active: false, start_date: 30.weeks.ago, end_date: 16.weeks.ago)
    past = FactoryBot.create(:project, user: student, unit: previous)
    course = Course.create!(code: 'OWN', name: 'Enrolled', version: '1', kind: 'degree')
    other = Course.create!(code: 'OTHER', name: 'Not enrolled', version: '1', kind: 'degree')
    course.unit_definitions << definition
    other.unit_definitions << definition
    student.courses << course

    level = create_skill_level
    add_evidence(current, level)
    add_evidence(current, level, task_index: 1, endorsed_at: Time.zone.now)
    add_evidence(past, level, endorsed_at: Time.zone.now)
    add_evidence(FactoryBot.create(:project, unit: current.unit), level)
    add_auth_header_for(user: student)

    get "/api/users/#{student.id}/skill_progress"

    assert_equal 200, last_response.status, last_response_body
    assert_equal level.id, last_response_body.fetch('levels').sole.fetch('id')
    units = last_response_body.fetch('units')
    assert_equal [current.id, past.id], units.pluck('project_id')
    assert_equal ['OWN'], units.first.fetch('course_codes')
    assert_equal({ 'skill_level_id' => level.id, 'submitted' => 2, 'endorsed' => 1 }, units.first.fetch('evidence').sole)
    assert_equal({ 'skill_level_id' => level.id, 'submitted' => 1, 'endorsed' => 1 }, units.last.fetch('evidence').sole)

    add_auth_header_for(user: FactoryBot.create(:user, :auditor))
    get "/api/users/#{student.id}/skill_progress"
    assert_equal 200, last_response.status, last_response_body
    assert_equal [past.id], last_response_body.fetch('units').pluck('project_id')
  end

  def test_user_skill_progress_omits_withdrawn_and_empty_units_and_old_evidence
    student = FactoryBot.create(:user, :student)
    level = create_skill_level
    project = FactoryBot.create(:project, user: student)
    add_evidence(project, level, archived_at: Time.zone.now)
    add_evidence(project, level, superseded_at: Time.zone.now, endorsed_at: Time.zone.now)
    withdrawn = FactoryBot.create(:project, user: student)
    add_evidence(withdrawn, level)
    withdrawn.update!(enrolled: false)
    FactoryBot.create(:project, user: student)
    add_auth_header_for(user: student)

    get "/api/users/#{student.id}/skill_progress"

    assert_equal 200, last_response.status, last_response_body
    assert_empty last_response_body.fetch('units')
    assert_empty last_response_body.fetch('levels')
  end

  def test_user_skill_progress_limits_access_to_the_owner_and_authorised_profile_viewers
    project = FactoryBot.create(:project)
    add_evidence(project, create_skill_level)
    path = "/api/users/#{project.user_id}/skill_progress"
    [:student, :tutor, :convenor].each do |role|
      add_auth_header_for(user: FactoryBot.create(:user, role))
      get path
      assert_equal 403, last_response.status, last_response_body
    end

    add_auth_header_for(user: FactoryBot.create(:user, :admin))
    get path
    assert_equal 200, last_response.status, last_response_body
    assert_equal project.id, last_response_body.fetch('units').sole.fetch('project_id')

    add_auth_header_for(user: FactoryBot.create(:user, :auditor))
    get path
    assert_equal 200, last_response.status, last_response_body
    assert_empty last_response_body.fetch('units')
    assert_empty last_response_body.fetch('levels')
  end

  private

  def create_skill_level
    framework = SkillFramework.create!(code: 'OVERVIEW', name: 'Test framework', version: '1')
    skill = framework.skills.create!(code: 'PROG', name: 'Programming')
    skill.skill_levels.create!(name: 'Level 1', rank: 1)
  end

  def add_evidence(project, level, task_index: 0, **attributes)
    task = project.task_for_task_definition(project.unit.task_definitions[task_index])
    task.skill_evidences.create!(skill_level: level, submission_key: SecureRandom.uuid, submitted_at: Time.zone.now, **attributes)
  end
end
