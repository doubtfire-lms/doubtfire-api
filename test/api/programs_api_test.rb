require 'test_helper'

class ProgramsApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  def setup
    super
    @program = teaching_unit(tutorials: 1)
    @staff = @program.main_convenor_user
    @child = teaching_unit
    @child.employ_staff(@staff, Role.convenor)
    add_auth_header_for(user: @staff)
    @url = "/api/programs/#{@program.id}"
    post_json @url, {}
    assert_equal 201, last_response.status, last_response.body
    @program.reload
  end

  def test_link_requires_management_of_both_units
    unrelated = teaching_unit
    post_json "#{@url}/children/#{unrelated.id}", {}
    assert_equal 403, last_response.status
    assert_nil unrelated.reload.program_id
    add_auth_header_for(user: FactoryBot.create(:user, :student))
    get "#{@url}/inbox"
    assert_equal 403, last_response.status
  end

  def test_conflicts_are_atomic_and_renaming_the_local_definition_allows_linking
    shared = definition(@program, 'Weekly note', 'N1')
    local = definition(@child, 'Field exercise', 'N1')
    assert_raises(ActiveRecord::RecordInvalid) { ProgramLink.new(@program, @child).link! }
    assert_nil @child.reload.program_id
    assert_empty @child.program_sync_links
    local.update!(abbreviation: 'F1')
    link_child
    assert_equal 2, @child.task_definitions.count
    copy = @child.task_definitions.find_by!(abbreviation: 'N1')
    assert_equal shared.id, ProgramSyncLink.for_copy(copy).source_id
    shared.update!(abbreviation: 'N2', description: 'A new description')
    assert_equal 'N2', copy.reload.abbreviation
    assert_equal 'A new description', copy.description
    assert_raises(ActiveRecord::RecordInvalid) { copy.update!(weighting: 2) }
    assert_equal 'F1', local.reload.abbreviation
    stream = FactoryBot.create(:tutorial_stream, unit: @child)
    copy.reload.update!(tutorial_stream: stream)
    shared.update!(weighting: 8)
    assert_equal stream, copy.reload.tutorial_stream
    assert_equal 8, copy.weighting
  end

  def test_unit_api_exposes_inheritance_and_allows_only_local_feedback_routing
    shared = definition(@program, 'Reading notes', 'R1')
    stream = FactoryBot.create(:tutorial_stream, unit: @program)
    link_child
    copy = @child.task_definitions.find_by!(abbreviation: 'R1')
    local = FactoryBot.create(:tutorial_stream, unit: @child)
    get "/api/units/#{@child.id}"
    assert_equal 200, last_response.status, last_response.body
    assert_equal @program.id, last_response_body['program_id']
    assert_equal [copy.id], last_response_body.dig('inherited_records', 'TaskDefinition')
    assert_equal [@child.tutorial_streams.find_by!(abbreviation: stream.abbreviation).id],
                 last_response_body.dig('inherited_records', 'TutorialStream')

    url = "/api/units/#{@child.id}/task_definitions/#{copy.id}"
    put_json url, { task_def: { weighting: 3 } }
    assert_equal 400, last_response.status, last_response.body
    assert_equal shared.weighting, copy.reload.weighting
    put_json url, { task_def: { tutorial_stream_abbr: local.abbreviation } }
    assert_equal 200, last_response.status, last_response.body
    assert_equal stream, shared.reload.tutorial_stream
    shared.update!(description: 'New reading material')
    assert_equal local, copy.reload.tutorial_stream
    assert_equal shared.description, copy.description
  end

  def test_staff_keep_the_higher_role_and_unlink_keeps_local_copies
    main_id = @child.main_convenor_id
    @program.employ_staff(@child.main_convenor_user, Role.tutor)
    teacher = FactoryBot.create(:user, :convenor)
    @child.employ_staff(teacher, Role.tutor)
    @program.employ_staff(teacher, Role.convenor)
    @program.tutorials.first.update!(unit_role: @program.unit_role_for(teacher))
    link_child
    assert_equal main_id, @child.main_convenor_id
    assert @child.reload.main_convenor.is_convenor?
    assert @child.unit_role_for(teacher).is_convenor?
    tutorial = @child.tutorials.first
    assert_equal @child.unit_role_for(teacher), tutorial.unit_role
    shared = definition(@program, 'Field notes', 'F1')
    copy = @child.task_definitions.find_by!(abbreviation: 'F1')
    delete "#{@url}/children/#{@child.id}"
    assert last_response.successful?, last_response.body
    assert_nil @child.reload.program_id
    assert_empty @child.program_sync_links
    copy.reload.update!(description: 'Local notes')
    shared.update!(description: 'New notes')
    assert_equal 'Local notes', copy.reload.description
    assert_equal teacher, tutorial.reload.tutor
    assert @child.unit_role_for(teacher).is_convenor?
  end

  def test_child_reports_active_program_roles_separately_from_local_roles
    teacher = FactoryBot.create(:user, :convenor)
    observer = FactoryBot.create(:user, :convenor)
    @program.employ_staff(teacher, Role.tutor)
    @program.employ_staff(observer, Role.convenor)
    @program.unit_role_for(observer).update!(observer_only: true)
    @child.employ_staff(teacher, Role.convenor)
    link_child

    get "/api/units/#{@child.id}"
    assert_equal 200, last_response.status, last_response.body
    roles = last_response_body.fetch('program_staff_roles')
    assert_equal 'Convenor', roles.fetch(@child.unit_role_for(@staff).id.to_s)
    assert_equal 'Tutor', roles.fetch(@child.unit_role_for(teacher).id.to_s)
    assert_not roles.key?(@child.unit_role_for(observer).id.to_s)
    assert_includes last_response_body.dig('inherited_records', 'UnitRole'), @child.unit_role_for(observer).id

    @child.unit_role_for(teacher).update!(role: Role.tutor)
    assert_raises(ActiveRecord::RecordInvalid) { @child.unit_role_for(teacher).update!(observer_only: true) }
    add_auth_header_for(user: teacher)
    get "/api/units/#{@child.id}"
    assert_equal 200, last_response.status, last_response.body
    assert_not last_response_body.key?('program_staff_roles')
  end

  def test_inbox_combines_distinct_submissions_and_local_tasks_and_blocks_deletion
    shared = definition(@program, 'Lab diary', 'L1')
    link_child
    second = teaching_unit
    ProgramLink.new(@program, second).link!
    local = definition(second, 'Safety review', 'R1')
    student = FactoryBot.create(:user, :student)
    [@child, second].each do |unit|
      project = unit.enrol_student(student, @program.tutorials.first.campus)
      unit.task_definitions.each do |td|
        project.task_for_task_definition(td).update!(submission_date: Time.current, task_status: TaskStatus.ready_for_feedback)
      end
    end
    get "#{@url}/inbox"
    assert_equal 200, last_response.status, last_response.body
    rows = last_response_body
    assert_equal 3, rows.pluck('id').uniq.size
    assert_equal [@child.id, second.id].sort, rows.select { |row| row['source_id'] == shared.id }.pluck('unit_id').sort
    assert_nil rows.find { |row| row['task_definition_id'] == local.id }['source_id']
    assert_raises(ActiveRecord::RecordInvalid) { shared.destroy! }
    assert_equal 2, ProgramSyncLink.for_source(shared).count
    assert_equal 3, Task.where(id: rows.pluck('id')).count
  end

  def test_removing_an_unused_shared_task_also_removes_nested_links
    link_child
    shared = definition(@program, 'Draft outline', 'D1')
    prompt = shared.discussion_prompts.create!(content: 'Discuss your outline', priority: 1)
    assert_equal 1, ProgramSyncLink.for_source(prompt).count
    shared.destroy!
    assert_empty @child.task_definitions
    assert_empty ProgramSyncLink.for_source(prompt)
    assert_empty ProgramSyncLink.for_source(shared)
  end

  def test_files_and_content_links_follow_task_edits_and_survive_unlink
    shared = definition(@program, 'Paper journal', 'J1')
    link_child
    copy = @child.task_definitions.find_by!(abbreviation: 'J1')
    Dir.mktmpdir('program-files') do |dir|
      paths = lambda do |unit, *_args|
        path = File.join(dir, unit.id.to_s)
        FileUtils.mkdir_p(path)
        "#{path}/"
      end
      FileHelper.stub(:task_file_dir_for_unit, paths) do
        upload = File.join(dir, 'handout.pdf')
        File.write(upload, 'New handout')
        shared.add_task_sheet(upload)
        assert_equal 'New handout', File.read(copy.task_sheet)
        assert_raises(ActiveRecord::RecordInvalid) { copy.remove_task_sheet }

        archive = File.join(dir, 'learning.zip')
        Zip::File.open(archive, create: true) do |zip|
          zip.get_output_stream('index.html') { |page| page.write('Study notes') }
        end
        site = @program.unit_content_sites.create!(name: 'Reference', original_filename: 'learning.zip',
                                                   archive_path: archive, root_dir: '/')
        link = @program.unit_content_links.create!(unit_content_site: site, context_type: 'task_definition',
                                                   context_key: shared.abbreviation, route: '/notes')
        copied_link = @child.unit_content_links.find_by!(context_key: 'J1')
        assert_equal @child, copied_link.unit_content_site.unit
        assert_not_equal site.archive_path, copied_link.unit_content_site.archive_path
        link.update!(route: '/exercises')
        assert_equal '/exercises', copied_link.reload.route
        ProgramLink.new(@program, @child).unlink!
        shared.remove_task_sheet
        link.destroy!
        assert_equal 'New handout', File.read(copy.task_sheet)
        assert_equal '/exercises', copied_link.reload.route
      end
    end
  end

  def test_full_default_group_does_not_prevent_enrolment_and_is_flagged_in_settings
    set = FactoryBot.create(:group_set, unit: @program, capacity: 2)
    group = FactoryBot.create(:group, group_set: set)
    link_child
    put_json "#{@url}/rules/#{set.id}", { initial_group_id: group.id }
    assert_equal 200, last_response.status, last_response.body
    students = Array.new(3) { @child.enrol_student(FactoryBot.create(:user, :student), group.tutorial.campus) }
    assert_equal 2, group.student_count
    assert students.last.enrolled?
    assert_empty students.last.groups
    get @url
    assert_equal 1, last_response_body.dig('rules', 0, 'unassigned', 0, 'count')
  end

  def test_company_capacity_counts_people_across_units
    company = FactoryBot.create(:group_set, unit: @program, capacity: 2)
    group = FactoryBot.create(:group, group_set: company)
    link_child
    other = teaching_unit
    ProgramLink.new(@program, other).link!
    first = @child.groups.first
    second = other.groups.first
    assert_equal @child.tutorials.first, first.tutorial
    student = FactoryBot.create(:user, :student)
    first.add_member(@child.enrol_student(student, group.tutorial.campus))
    second.add_member(other.enrol_student(student, group.tutorial.campus))
    assert_equal 1, group.student_count
    second.add_member(other.enrol_student(FactoryBot.create(:user, :student), group.tutorial.campus))
    assert first.at_capacity?
    assert_equal 2, ProgramMembership.counts(@child)[first.id]
    get "/api/units/#{@child.id}/group_sets/#{first.group_set_id}/groups"
    assert_equal 200, last_response.status, last_response.body
    assert_equal 2, last_response_body.first['student_count']
    get "/api/units/#{@program.id}"
    assert_equal 200, last_response.status, last_response.body
    assert_equal 2, last_response_body.dig('groups', 0, 'student_count')
    extra = @child.enrol_student(FactoryBot.create(:user, :student), group.tutorial.campus)
    assert_raises(ActiveRecord::RecordInvalid) { first.add_member(extra) }
  end

  def test_a_new_company_can_be_selected_after_rules_are_set_and_syncs_across_enrolments
    companies = FactoryBot.create(:group_set, unit: @program)
    first = FactoryBot.create(:group, group_set: companies)
    put_json "#{@url}/rules/#{companies.id}", { initial_group_id: first.id, advance_from_id: nil, advance_to_id: nil }
    assert_equal 200, last_response.status, last_response.body
    link_child
    other = teaching_unit
    ProgramLink.new(@program, other).link!
    student = FactoryBot.create(:user, :student)
    project = @child.enrol_student(student, first.tutorial.campus)
    second = other.enrol_student(student, first.tutorial.campus)
    assert_equal [first.name], second.groups.pluck(:name)
    added = FactoryBot.create(:group, group_set: companies)
    @child.groups.find_by!(name: added.name).add_member(project)
    assert_equal [added.name], second.reload.groups.pluck(:name)
    assert_equal 1, added.student_count
    assert_equal 0, first.student_count
    assert_equal 1, ProgramGroupAssignment.where(program: @program, user: student).count
  end

  def test_rollover_reuses_the_new_program_tasks_and_remaps_local_prerequisites
    definition(@program, 'Field log', 'F1')
    link_child
    local = definition(@child, 'Summary', 'S1')
    shared = @child.task_definitions.find_by!(abbreviation: 'F1')
    local.task_prerequisites.create!(prerequisite: shared, task_status_id: TaskStatus.ready_for_feedback.id)
    start_date = @program.start_date + 1.year
    end_date = @program.end_date + 1.year
    program = @program.reload.rollover(nil, start_date, end_date, nil)
    unit = @child.reload.rollover(nil, start_date, end_date, nil)
    assert_equal program, unit.program
    assert_equal 2, unit.task_definitions.count
    inherited = unit.task_definitions.find_by!(abbreviation: 'F1')
    assert inherited.inherited_from_program?
    assert_equal [inherited.id], unit.task_definitions.find_by!(abbreviation: 'S1').prerequisites.ids
  end

  def test_rollover_restores_the_latest_company_after_a_gap_and_advances_stage_once
    companies = FactoryBot.create(:group_set, unit: @program, name: 'Teams')
    stages = FactoryBot.create(:group_set, unit: @program, name: 'Stages')
    %w[Blue Gold].each { |name| FactoryBot.create(:group, group_set: companies, name: name) }
    first = FactoryBot.create(:group, group_set: stages, name: 'First')
    last = FactoryBot.create(:group, group_set: stages, name: 'Final')
    put_json "#{@url}/rules/#{companies.id}", {}
    assert_equal 200, last_response.status, last_response.body
    put_json "#{@url}/rules/#{stages.id}", { initial_group_id: first.id, advance_from_id: first.id, advance_to_id: last.id }
    assert_equal 200, last_response.status, last_response.body
    link_child
    student = FactoryBot.create(:user, :student)
    project = @child.enrol_student(student, first.tutorial.campus)
    assert_equal ['First'], project.groups.pluck(:name)
    %w[Blue Gold].each { |name| @child.groups.find_by!(name: name).add_member(project) }

    next_program = @program.reload.rollover(nil, @program.start_date + 1.year, @program.end_date + 1.year, nil)
    assert_equal @program.program_definition, next_program.program_definition
    assert_empty next_program.projects
    new_child = teaching_unit(start_date: next_program.start_date, end_date: next_program.end_date)
    ProgramLink.new(next_program, new_child).link!
    returning = new_child.enrol_student(student, first.tutorial.campus)
    assert_equal %w[Final Gold], returning.groups.order(:name).pluck(:name)
    new_child.groups.find_by!(name: 'First').add_member(returning)
    returning.update!(enrolled: false)
    new_child.enrol_student(student, first.tutorial.campus)
    assert_equal %w[First Gold], returning.reload.groups.order(:name).pluck(:name)
  end

  private

  def teaching_unit(**options)
    FactoryBot.create(:unit, with_students: false, task_count: 0, outcome_count: 0, tutorials: 0, **options)
  end

  def definition(unit, name, abbreviation)
    FactoryBot.create(:task_definition, :single_file_submission, unit: unit, name: name, abbreviation: abbreviation)
  end

  def link_child
    post_json "#{@url}/children/#{@child.id}", {}
    assert_equal 201, last_response.status, last_response.body
    assert_equal @program, @child.reload.program
  end
end
