require 'test_helper'
require 'csv'

class CompetencyCsvTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  def setup
    @framework = SkillFramework.create!(code: 'CSVTEST', version: '9', name: 'Test framework')
    @skill = @framework.skills.create!(code: 'PROG', name: 'Programming', description: '=example')
    @level = @skill.skill_levels.create!(rank: 2, name: 'Assist', official: true)
    @url = "/api/skill_frameworks/#{@framework.id}/csv"
    add_auth_header_for(user: FactoryBot.create(:user, :admin))
  end

  def test_framework_round_trip_edits_each_description_once_and_keeps_level_ids
    local = @skill.skill_levels.create!(rank: 1, name: 'Local level')
    archived = @framework.skills.create!(code: 'OLD', name: 'Retired', archived: true)
    rows = download(@url)
    assert_equal %w[framework skill skill level level], rows['row_type']
    assert_equal "'=example", rows[2]['description']
    assert_equal %w[false true], rows['official'].compact
    description = "Résumé, ‘quoted’\nSecond line"
    rows[2]['description'] = description
    rows[3]['description'] = 'Local description'

    upload(@url, "\uFEFF#{rows.to_csv}")

    assert_empty last_response_body['errors']
    assert_equal 2, last_response_body['success'].size
    assert_equal description, @skill.reload.description
    assert_equal 'Local description', local.reload.description
    assert_not local.official?
    assert @level.reload.official?
    assert archived.reload.archived?
    assert_equal [local.id, @level.id], @skill.skill_levels.order(:rank).ids

    upload(@url, download(@url).to_csv)
    assert_empty last_response_body['errors']
    assert_empty last_response_body['success']
    assert_equal 5, last_response_body['ignored'].size
  end

  def test_new_level_defaults_to_unofficial_and_skills_can_follow_their_levels
    data = CSV.generate do |csv|
      csv << SkillFrameworkCsv::HEADERS
      csv << ['level', 'CSVTEST', '9', 'DESN', 1, 'Level 1']
      csv << ['skill', 'CSVTEST', '9', 'DESN', nil, 'Design']
    end

    upload(@url, data)

    assert_empty last_response_body['errors']
    level = @framework.skills.find_by!(code: 'DESN').skill_levels.sole
    assert_equal 1, level.rank
    assert_not level.official?
    assert_equal '=example', @skill.reload.description
  end

  def test_invalid_rank_wrong_version_and_duplicate_rows_roll_back_the_whole_file
    rows = download(@url)
    rows[1]['description'] = 'Should be rolled back'
    rows[2]['rank'] = '1.5'
    rows << rows[1].fields
    rows << ['level', 'CSVTEST', '8', 'PROG', 4, 'Wrong version']

    upload(@url, rows.to_csv)

    assert_empty last_response_body['success']
    assert_equal 3, last_response_body['errors'].size
    assert_equal '=example', @skill.reload.description
    assert_equal [@level.id], @skill.skill_levels.ids
  end

  def test_curriculum_round_trip_preserves_core_electives_and_shared_requirements
    course = Course.create!(code: 'CSVDEG', name: 'IT', kind: 'degree', version: '2026')
    course.skill_frameworks << @framework
    course.course_skill_requirements.create!(skill: @skill, skill_level: @level)
    group = course.course_unit_groups.create!(name: 'Options', position: 0, min_units: 1)
    core = UnitDefinition.create!(code: 'CSV101', name: 'Core', version: '1')
    elective = UnitDefinition.create!(code: 'CSV102', name: 'Elective', version: '1')
    core.unit_definition_skill_requirements.create!(skill: @skill, skill_level: @level)
    course.unit_definitions << core
    course.course_unit_definitions.create!(unit_definition: elective, course_unit_group: group)
    major = Course.create!(code: 'CSVMAJ', name: 'Software', kind: 'major', version: '2026')
    major.unit_definitions << core

    rows = download('/api/courses/csv')
    core_rows = rows.select { |row| row['row_type'] == 'unit' && row['unit_code'] == core.code }
    core_rows.sole['description'] = 'Updated shared unit'
    rows.find { |row| row['course_code'] == course.code && row['row_type'] == 'course' }['description'] = 'Updated degree'
    upload('/api/courses/csv', rows.to_csv)

    assert_empty last_response_body['errors']
    assert_equal 'Updated degree', course.reload.description
    assert_equal 'Updated shared unit', core.reload.description
    assert_equal core, major.reload.unit_definitions.sole
    assert_equal @level, course.course_skill_requirements.sole.skill_level
    assert_equal @level, core.unit_definition_skill_requirements.sole.skill_level
    assert_equal [elective.id], group.reload.course_unit_definitions.pluck(:unit_definition_id)
    assert_nil course.course_unit_definitions.find_by!(unit_definition: core).course_unit_group_id
  end

  def test_curriculum_csv_preserves_claim_caps_independently_of_skill_targets
    course = Course.create!(code: 'CLOUD', name: 'Cloud Studies', kind: 'degree', version: 'v1', student_claim_cap: 5)
    definition = UnitDefinition.create!(code: 'SKY101', name: 'Reading Clouds', version: 'v1', student_claim_cap: 4)
    course.student_skill_caps.create!(skill: @skill, cap: 3)
    definition.student_skill_caps.create!(skill: @skill, cap: 2)
    rows = download('/api/courses/csv')
    [course, definition].each do |owner|
      owner.update!(student_claim_cap: nil)
      owner.student_skill_caps.destroy_all
    end

    upload('/api/courses/csv', rows.to_csv)
    assert_empty last_response_body.fetch('errors')
    assert_equal 5, course.reload.student_claim_cap
    assert_equal 3, course.student_skill_caps.sole.cap
    assert_equal 4, definition.reload.student_claim_cap
    assert_equal 2, definition.student_skill_caps.sole.cap
    assert_empty course.course_skill_requirements
    assert_empty definition.unit_definition_skill_requirements
  end

  def test_course_import_resolves_new_definitions_and_rejects_unknown_levels
    data = CSV.generate do |csv|
      csv << CourseCsv::HEADERS
      csv << ['placement', 'DEG', 'v1', 'TEST101', 'v1', nil, nil, nil, 0]
      csv << ['unit_skill', nil, nil, 'TEST101', 'v1', nil, nil, nil, nil, nil, 'CSVTEST', '9', 'PROG', 2]
      csv << ['course_skill', 'DEG', 'v1', nil, nil, nil, nil, nil, nil, nil, 'CSVTEST', '9', 'PROG', 2]
      csv << ['course', 'DEG', 'v1', nil, nil, 'Degree', nil, 'degree']
      csv << ['group', 'DEG', 'v1', nil, nil, 'Electives', nil, nil, 0, 1]
      csv << ['framework', 'DEG', 'v1', nil, nil, nil, nil, nil, nil, nil, 'CSVTEST', '9']
      csv << ['unit', nil, nil, 'TEST101', 'v1', 'Pocket Weather: Bottling Clouds']
    end

    upload('/api/courses/csv', data.sub('PROG,2', 'PROG,99'))
    assert_not_empty last_response_body['errors']
    assert_not Course.exists?(code: 'DEG', version: 'v1')
    assert_not UnitDefinition.exists?(code: 'TEST101', version: 'v1')

    upload('/api/courses/csv', data)
    assert_empty last_response_body['errors']
    course = Course.find_by!(code: 'DEG', version: 'v1')
    assert_equal @level, course.course_skill_requirements.sole.skill_level
    assert_equal @level, course.unit_definitions.sole.unit_definition_skill_requirements.sole.skill_level
    assert_equal 'Pocket Weather: Bottling Clouds', course.unit_definitions.sole.name
    assert_equal 'Electives', course.course_unit_definitions.sole.course_unit_group.name
  end

  def test_curriculum_import_reports_invalid_new_and_existing_unit_names
    existing = UnitDefinition.new(code: 'TEST201', version: 'v1', name: 'Clouds, Fog and Mist')
    existing.save!(validate: false)
    data = CSV.generate do |csv|
      csv << CourseCsv::HEADERS
      csv << ['unit', nil, nil, 'TEST202', 'v1', 'Pocket Weather: Collecting Dew']
      csv << ['unit', nil, nil, existing.code, existing.version, existing.name]
      csv << ['unit', nil, nil, 'TEST203', 'v1', 'Cloud Origami; Folding Fog']
    end

    upload('/api/courses/csv', data)

    result = last_response_body
    assert_empty result.fetch('success')
    errors = result.fetch('errors')
    invalid_rows = errors.map { |entry| entry.fetch('row').values_at('row', 'unit_code') }
    assert_equal [[3, 'TEST201'], [4, 'TEST203']], invalid_rows.sort
    errors.each { |entry| assert_includes entry.fetch('message'), 'Name contains unsupported characters' }
    assert_equal 'Clouds, Fog and Mist', existing.reload.name
    assert_not UnitDefinition.exists?(code: %w[TEST202 TEST203], version: 'v1')
  end

  def test_curriculum_import_reports_duplicate_rows_before_any_writes
    data = CSV.generate do |csv|
      csv << CourseCsv::HEADERS
      csv << ['course', 'FOG', 'v1', nil, nil, 'Cloud Studies', nil, 'degree']
      csv << ['group', 'FOG', 'v1', nil, nil, 'Weather', nil, nil, '01', 1]
      csv << ['group', 'FOG', 'v1', nil, nil, 'Kites', nil, nil, '1', 1]
      csv << ['unit', nil, nil, 'FOG101', 'v1', 'Reading Clouds']
      csv << ['unit', nil, nil, 'fog101', 'v1', 'Reading Mist']
      csv << ['placement', 'FOG', 'v1', 'FOG101', 'v1', nil, nil, nil, 'core']
      csv << ['placement', 'FOG', 'v1', 'FOG101', 'v1', nil, nil, nil, '01']
    end

    assert_empty curriculum_writes_during_import(data)
    result = last_response_body
    assert_empty result.fetch('success')
    errors = result.fetch('errors').map { |entry| [entry.fetch('row').fetch('row'), entry.fetch('message')] }
    assert_equal [
      [4, 'Duplicate of row 3. No changes were saved.'],
      [6, 'Duplicate of row 5. No changes were saved.'],
      [8, 'Duplicate of row 7. No changes were saved.']
    ], errors
  end

  def test_only_admins_can_transfer_curriculum_csvs
    add_auth_header_for(user: FactoryBot.create(:user, :convenor))
    [@url, '/api/courses/csv'].each do |url|
      get url
      assert_equal 403, last_response.status
      upload(url, "name,description\nFoo,Bar\n", status: 403)
    end
  end

  private

  def curriculum_writes_during_import(data)
    writes = []
    subscriber = lambda do |event|
      sql = event.payload.fetch(:sql)
      writes << sql if sql.match?(/\A(?:INSERT|UPDATE|DELETE)\b/i) && sql.match?(/\b(?:courses|unit_definitions|course_unit_groups)\b/i)
    end
    ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') { upload('/api/courses/csv', data) }
    writes
  end

  def download(url)
    get url
    assert_equal 200, last_response.status, last_response.body
    assert_includes last_response.headers['content-disposition'], '.csv'
    CSV.parse(last_response.body.dup.force_encoding('UTF-8'), headers: true)
  end

  def upload(url, data, status: 201)
    Tempfile.create(['curriculum', '.csv']) do |file|
      file.write(data)
      file.flush
      post url, file: Rack::Test::UploadedFile.new(file.path, 'text/csv')
      assert_equal status, last_response.status, last_response.body
    end
  end
end
