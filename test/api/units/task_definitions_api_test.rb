require 'test_helper'
require 'tmpdir'

class TaskDefinitionsTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper
  include TestHelpers::TestFileHelper
  include TestHelpers::TiiTestHelper

  def app
    Rails.application
  end

  def all_task_def_keys
    %w[
      name
      description
      target_grade
      group_set_id
      start_date
      target_date
      due_date
      abbreviation
      restrict_status_updates
      plagiarism_warn_pct
      is_graded
      max_quality_pts
    ]
  end

  def test_task_definition_cud
    unit = FactoryBot.create(:unit, task_count: 0, group_sets: 1, stream_count: 1)

    assert_equal 0, unit.task_definitions.count

    data_to_post = {
      task_def: {
        tutorial_stream_abbr: unit.tutorial_streams.first.abbreviation,
        name: 'New Task Def',
        description: 'First task def',
        weighting: 4,
        target_grade: 1,
        group_set_id: unit.group_sets.first.id,
        start_date: unit.start_date,
        target_date: unit.start_date + 7.days,
        due_date: unit.start_date + 21.days,
        abbreviation: 'P1.1',
        restrict_status_updates: false,
        upload_requirements: '[ { "key": "file0", "name": "Shape Class", "type": "document" } ]',
        plagiarism_warn_pct: 80,
        is_graded: false,
        max_quality_pts: 0
      }
    }

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    post_json "/api/units/#{unit.id}/task_definitions", data_to_post
    assert_equal 201, last_response.status, last_response_body
    assert_equal 1, unit.task_definitions.count

    td = unit.task_definitions.first

    assert_json_matches_model td, last_response_body, all_task_def_keys
    assert_equal [{ "key" => "file0", "name" => "Shape Class", "type" => "document" }], td.upload_requirements
    assert_equal unit.tutorial_streams.first.id, td.tutorial_stream_id
    assert_equal 4, td.weighting

    data_to_put = {
      task_def: {
        tutorial_stream_abbr: unit.tutorial_streams.last.abbreviation,
        name: 'New Task Def 1',
        description: 'First task def 1',
        weighting: 2,
        target_grade: 2,
        group_set_id: nil,
        start_date: unit.start_date + 2.days,
        target_date: unit.start_date + 9.days,
        due_date: unit.start_date + 23.days,
        abbreviation: 'P1.2',
        restrict_status_updates: true,
        upload_requirements: [{ key: "file0", name: "Other Class", type: "document" }].to_json,
        plagiarism_warn_pct: 80,
        is_graded: false,
        max_quality_pts: 0
      }
    }

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    put_json "/api/units/#{unit.id}/task_definitions/#{td.id}", data_to_put
    assert_equal 200, last_response.status, last_response.inspect

    td.reload

    assert_json_matches_model td, last_response_body, all_task_def_keys
    assert_equal unit.tutorial_streams.last.id, td.tutorial_stream_id
    assert_equal [{ "key" => "file0", "name" => "Other Class", "type" => "document" }], td.upload_requirements
    assert_equal 2, td.weighting
  end

  def test_update_grade_dates_without_other_task_fields
    unit = FactoryBot.create(:unit, task_count: 1, with_students: false, allow_flexible_dates: true)
    task = unit.task_definitions.first
    task.grade_due_dates.create!(target_grade: 1, start_date: unit.start_date)
    defaults = task.attributes.slice('start_date', 'target_date', 'due_date')
    url = "/api/units/#{unit.id}/task_definitions/#{task.id}"
    add_auth_header_for(user: unit.main_convenor_user)

    target = unit.start_date.to_date + 2.weeks
    put_json url, { task_def: { grade_due_dates: [{ target_grade: 2, target_due_date: target }] } }
    assert_equal 200, last_response.status, last_response.body
    assert_equal target, task.reload.grade_target_date(2).to_date
    assert_equal [1, 2], last_response_body['grade_due_dates'].pluck('target_grade').sort

    put_json url, { task_def: { grade_due_dates: [{ target_grade: 2 }] } }
    assert_equal 200, last_response.status, last_response.body
    assert_equal [1], task.reload.grade_due_dates.pluck(:target_grade)
    assert_equal defaults, task.attributes.slice('start_date', 'target_date', 'due_date')
  end

  def test_post_invalid_file_tasksheet
    test_unit = FactoryBot.create(:unit, with_students: false, task_count: 1)
    test_task_definition_id = test_unit.task_definitions.first.id

    data_to_post = {
      file: 'rubbish_path'
    }

    # Add auth_token and username to header
    add_auth_header_for(user: test_unit.main_convenor_user)

    post_json "/api/units/#{test_unit.id}/task_definitions/#{test_task_definition_id}/task_sheet", data_to_post

    assert last_response_body.key?('error')
  end

  def test_update_rejects_unsupported_similarity_language
    unit = FactoryBot.create(:unit, with_students: false, task_count: 1)
    task_definition = unit.task_definitions.first
    add_auth_header_for(user: unit.main_convenor_user)

    put_json "/api/units/#{unit.id}/task_definitions/#{task_definition.id}",
             { task_def: { similarity_language: 'java; touch /tmp/injected' } }

    assert_equal 400, last_response.status, last_response_body
    assert_nil task_definition.reload.similarity_language
  end

  def test_post_tasksheet
    test_unit = Unit.first
    test_task_definition = TaskDefinition.first

    Dir.mktmpdir('private-task-sheet') do |dir|
      source = Rails.root.join('test_files/submissions/00_question.pdf')
      upload_path = File.join(dir, 'task-sheet.pdf')
      FileUtils.cp(source, upload_path)
      FileUtils.chmod(0o600, upload_path)
      assert_equal 0o600, File.stat(upload_path).mode & 0o777

      # Add auth_token and username to header
      add_auth_header_for(user: test_unit.main_convenor_user)

      post "/api/units/#{test_unit.id}/task_definitions/#{test_task_definition.id}/task_sheet",
           file: Rack::Test::UploadedFile.new(upload_path, 'application/pdf')

      assert_equal 201, last_response.status
      task_sheet = test_task_definition.task_sheet
      assert File.file?(task_sheet)
      assert_equal File.size(source), File.size(task_sheet)
      assert_equal 0o644, File.stat(task_sheet).mode & 0o777

      get "/api/units/#{test_unit.id}/task_definitions/#{test_task_definition.id}/task_pdf.json"
      assert_equal 200, last_response.status
      assert_equal File.size(task_sheet), last_response.length
    end
  end

  def test_post_task_pdfs_extracts_task_sheet_into_unit_directory
    unit = FactoryBot.create(:unit, with_students: false, task_count: 1)
    task_definition = unit.task_definitions.first
    source_pdf = Rails.root.join('test_files/submissions/00_question.pdf')
    entry_name = "#{task_definition.abbreviation}-sample.pdf"

    Dir.mktmpdir('task-pdfs') do |task_dir|
      FileHelper.stub(:task_file_dir_for_unit, "#{task_dir}/") do
        Tempfile.create(['task-pdfs', '.zip']) do |archive|
          Zip::File.open(archive.path, create: true) do |zip|
            zip.add(entry_name, source_pdf.to_s)
          end

          add_auth_header_for(user: unit.main_convenor_user)
          post "/api/units/#{unit.id}/task_definitions/task_pdfs",
               file: Rack::Test::UploadedFile.new(archive.path, 'application/zip')

          assert_equal 201, last_response.status, last_response.body
          assert_equal [{ 'row' => entry_name, 'message' => "Added as task #{task_definition.abbreviation}" }], last_response_body['success']
          assert_equal File.binread(source_pdf), File.binread(task_definition.task_sheet(false))
          assert_equal 0o644, File.stat(task_definition.task_sheet(false)).mode & 0o777
        end
      end
    end
  end

  def test_post_task_resources
    test_unit_id = Unit.first.id
    td = Unit.first.task_definitions.first

    td.upload_requirements = [
      {
        key: 'file0',
        name: 'Report x',
        tii_check: false,
        type: 'document',
        tii_pct: 35
      }
    ]
    td.save!

    test_task_definition_id = td.id

    start_count = TiiActionUploadTaskResources.count

    data_to_post = {
      file: upload_file('test_files/TestWordDoc.docx.zip', 'application/zip')
    }

    # Add auth_token and username to header
    add_auth_header_for(user: Unit.first.main_convenor_user)

    post "/api/units/#{test_unit_id}/task_definitions/#{test_task_definition_id}/task_resources", data_to_post

    assert_equal 201, last_response.status, last_response_body
    assert_equal 0o644, File.stat(td.task_resources).mode & 0o777

    # No tii check in task def, so no job should be created
    assert_equal start_count, TiiActionUploadTaskResources.count

    # Add tii check to task definition
    td.upload_requirements = [
      {
        key: 'file0',
        name: 'Report x',
        tii_check: true,
        type: 'document',
        tii_pct: 35
      }
    ]

    # Save will trigger TII integration
    create_tii_group_stub = stub_request(:put, %r{https://localhost/api/v1/groups/.*})
                            .with(tii_headers)
                            .with(body: /.*id.*.*name.*type.*ASSIGNMENT.*group_context.*id.*name.*due_date.*report_generation.*IMMEDIATELY_AND_DUE_DATE.*/)
                            .to_return(status: 200, body: "", headers: {})

    post_attachment_stub = stub_request(:post, %r{https://localhost/api/v1/groups/.*/attachments})
                           .with(tii_headers)
                           .with(body: "{\"title\":\"TestWordDoc.docx\",\"template\":false}")
                           .to_return(
                             status: 200,
                             body: TCAClient::AddGroupAttachmentResponse.new(
                               id: SecureRandom.uuid
                             ).to_json,
                             headers: {}
                           )

    upload_stub = stub_request(:put, %r{https://localhost/api/v1/groups/.*/attachments/.*/original})
                  .with(tii_headers)
                  .with(headers: { 'Content-Type' => 'binary/octet-stream' })
                  .to_return(status: 200, body: '{ "message": "Successfully uploaded file for attachment ..." }', headers: {})

    delete_stub = stub_request(:delete, %r{https://localhost/api/v1/groups/.*/attachments/.*})
                  .with(tii_headers)
                  .to_return(status: 200, body: "", headers: {})

    td.save!

    # Saving the task definition triggers group attachments to be updated
    assert_equal start_count + 1, TiiActionUploadTaskResources.count
    assert_requested create_tii_group_stub, times: 1
    assert_requested post_attachment_stub, times: 1
    assert_requested upload_stub, times: 1
    assert_requested delete_stub, times: 0

    TaskPrerequisite.where(prerequisite_id: td.id).destroy_all
    td.destroy!
    assert_requested delete_stub, times: 1
  end

  def test_post_scorm
    test_unit = Unit.first
    test_task_definition = TaskDefinition.first

    data_to_post = {
      file: upload_file('test_files/numbas.zip', 'application/zip')
    }

    # Add auth_token and username to header
    add_auth_header_for(user: Unit.first.main_convenor_user)

    post "/api/units/#{test_unit.id}/task_definitions/#{test_task_definition.id}/scorm_data", data_to_post

    assert_equal 201, last_response.status
    assert test_task_definition.task_scorm_data

    assert_equal File.size(data_to_post[:file]), File.size(TaskDefinition.first.task_scorm_data)
    assert_equal 0o644, File.stat(test_task_definition.task_scorm_data).mode & 0o777
  end

  def test_overseer_test_upload_does_not_create_skill_evidence
    unit = FactoryBot.create(:unit, with_students: false, task_count: 1)
    task_definition = unit.task_definitions.sole
    task_definition.update!(upload_requirements: [{ 'key' => 'file0', 'name' => 'Flight Log', 'type' => 'document' }])
    framework = SkillFramework.create!(code: 'KITES', name: 'Kite Workshop', version: '1')
    skill = framework.skills.create!(code: 'GLIDE', name: 'Kite Tuning')
    level = skill.skill_levels.create!(name: 'Level 1', rank: 1)
    task_definition.task_definition_skill_mappings.create!(skill: skill, skill_level: level)
    convenor = unit.main_convenor_user
    add_auth_header_for(user: convenor)
    upload = with_file('test_files/submissions/00_question.pdf', 'application/pdf', {})

    Doubtfire::Application.config.stub(:overseer_enabled, true) do
      post "/api/units/#{unit.id}/task_definitions/#{task_definition.id}/test_overseer_assessment", upload
    end

    assert_equal 201, last_response.status, last_response_body
    project = unit.projects.find_by!(user: convenor)
    task = project.task_for_task_definition(task_definition)
    assert task.file_uploaded_at
    assert_empty task.skill_evidences
  end

  def test_submission_creates_folders
    unit = Unit.first
    td = TaskDefinition.new({
                              unit_id: unit.id,
                              tutorial_stream: unit.tutorial_streams.first,
                              name: 'test_submission_creates_folders',
                              description: 'test def',
                              weighting: 4,
                              target_grade: 0,
                              start_date: unit.start_date + 1.week,
                              target_date: unit.start_date + 2.weeks,
                              abbreviation: 'test_submission_creates_folders',
                              restrict_status_updates: false,
                              upload_requirements: [{ "key" => "file0", "name" => "Shape Class", "type" => "document" }],
                              plagiarism_warn_pct: 0.8,
                              is_graded: false,
                              max_quality_pts: 0
                            })
    td.save!

    data_to_post = {
      trigger: 'ready_for_feedback'
    }

    data_to_post = with_file('test_files/submissions/00_question.pdf', 'application/pdf', data_to_post)

    project = unit.active_projects.first

    path = FileHelper.student_work_dir(:new, nil, false)
    FileUtils.rm_rf path

    assert_not File.directory? path

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    post "/api/projects/#{project.id}/task_def_id/#{td.id}/submission", data_to_post

    assert_equal 201, last_response.status, last_response_body

    assert File.directory? path

    task = project.task_for_task_definition(td)

    assert File.directory? FileHelper.student_work_dir(:new, task, false)
    assert File.exist? File.join(FileHelper.student_work_dir(:new, task, false), '000-document.pdf')

    task.destroy

    assert_not File.directory? FileHelper.student_work_dir(:new, task, false)

    td.destroy
  end

  def test_change_to_group_after_submissions
    unit = Unit.first
    td = TaskDefinition.new({
                              unit_id: unit.id,
                              tutorial_stream: unit.tutorial_streams.first,
                              name: 'Task to switch from ind to group after submission',
                              description: 'test def',
                              weighting: 4,
                              target_grade: 0,
                              start_date: unit.start_date + 1.week,
                              target_date: unit.start_date + 2.weeks,
                              abbreviation: 'TaskSwitchIndGrp',
                              restrict_status_updates: false,
                              upload_requirements: [{ "key" => 'file0', "name" => 'Shape Class', "type" => 'document' }],
                              plagiarism_warn_pct: 0.8,
                              is_graded: false,
                              max_quality_pts: 0
                            })
    td.save!

    data_to_post = {
      trigger: 'ready_for_feedback'
    }

    data_to_post = with_file('test_files/submissions/00_question.pdf', 'application/pdf', data_to_post)

    project = unit.active_projects.first

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    post "/api/projects/#{project.id}/task_def_id/#{td.id}/submission", data_to_post

    assert_equal 201, last_response.status

    task = project.task_for_task_definition(td)
    assert finish_submission_with_fixture_pdf(task)
    path = task.zip_file_path_for_done_task
    assert path
    assert File.exist? path

    # Change it to a group task

    group_set = GroupSet.create!({ name: 'test group set', unit: unit })
    group_set.save!

    td.group_set = group_set
    assert_not td.save

    task.reload
    task.task_definition = td
    path = task.zip_file_path_for_done_task
    assert path
    assert File.exist? path

    td.destroy
    assert_not File.exist? path
  end

  def test_task_related_to_task_def
    unit = FactoryBot.create(:unit, with_students: false)

    campus = FactoryBot.create(:campus)
    project = FactoryBot.create(:project, unit: unit, campus: campus)

    # Make sure there are no enrolments for the project
    assert_empty project.tutorial_enrolments

    tutorial_stream = FactoryBot.create(:tutorial_stream, unit: unit)
    task_def = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream, target_grade: project.target_grade)
    task = project.task_for_task_definition(task_def)

    # Reload the unit
    unit.reload

    assert_equal 1, unit.student_tasks.count
    assert_equal task, unit.student_tasks.first

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the first task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project.id, last_response_body.first['project_id']
    assert_nil last_response_body.first['tutorial_id']
    assert_equal task.id, last_response_body.first['id']
  end

  def test_task_related_to_task_def_when_its_stream_is_null
    unit = FactoryBot.create(:unit, with_students: false)

    campus = FactoryBot.create(:campus)
    project = FactoryBot.create(:project, unit: unit, campus: campus)

    # Make sure there are no enrolments for the project
    assert_empty project.tutorial_enrolments

    tutorial_stream = nil
    task_def_first = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream, target_grade: project.target_grade)
    task_def_second = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream, target_grade: project.target_grade)
    task_first = project.task_for_task_definition(task_def_first)
    task_second = project.task_for_task_definition(task_def_second)

    # Reload the unit
    unit.reload

    assert_equal 2, unit.student_tasks.count
    assert_equal task_first, unit.student_tasks.first
    assert_equal task_second, unit.student_tasks.second

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the first task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_first.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project.id, last_response_body.first['project_id']
    assert_nil last_response_body.first['tutorial_id']
    assert_equal task_first.id, last_response_body.first['id']

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the second task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_second.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project.id, last_response_body.first['project_id']
    assert_nil last_response_body.first['tutorial_id']
    assert_equal task_second.id, last_response_body.first['id']

    tutorial = FactoryBot.create(:tutorial, unit: unit, tutorial_stream: tutorial_stream, campus: campus)
    tutorial_enrolment = project.enrol_in(tutorial)

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the first task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_first.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project.id, last_response_body.first['project_id']
    assert_equal tutorial.id, last_response_body.first['tutorial_id']
    assert_equal task_first.id, last_response_body.first['id']

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the second task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_second.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project.id, last_response_body.first['project_id']
    assert_equal tutorial.id, last_response_body.first['tutorial_id']
    assert_equal task_second.id, last_response_body.first['id']
  end

  def test_task_related_to_task_def_when_project_is_in_match_all
    unit = FactoryBot.create(:unit, with_students: false)

    campus = FactoryBot.create(:campus)
    project = FactoryBot.create(:project, unit: unit, campus: campus)

    # Make sure there are no enrolments for the project
    assert_empty project.tutorial_enrolments

    tutorial_stream = FactoryBot.create(:tutorial_stream, unit: unit)
    task_def_first = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream, target_grade: project.target_grade)
    task_def_second = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream, target_grade: project.target_grade)
    task_first = project.task_for_task_definition(task_def_first)
    task_second = project.task_for_task_definition(task_def_second)

    # Reload the unit
    unit.reload

    assert_equal 2, unit.student_tasks.count
    assert_not_nil task_def_first.tutorial_stream
    assert_not_nil task_def_second.tutorial_stream
    assert_equal task_first, unit.student_tasks.first
    assert_equal task_second, unit.student_tasks.second

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the first task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_first.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project.id, last_response_body.first['project_id']
    assert_nil last_response_body.first['tutorial_id']
    assert_equal task_first.id, last_response_body.first['id']

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the second task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_second.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project.id, last_response_body.first['project_id']
    assert_nil last_response_body.first['tutorial_id']
    assert_equal task_second.id, last_response_body.first['id']

    tutorial_stream = nil
    tutorial = FactoryBot.create(:tutorial, unit: unit, tutorial_stream: tutorial_stream, campus: campus)
    tutorial_enrolment = project.enrol_in(tutorial)

    # Make sure project is in match all
    assert_nil tutorial.tutorial_stream

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the first task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_first.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project.id, last_response_body.first['project_id']
    assert_equal tutorial.id, last_response_body.first['tutorial_id']
    assert_equal task_first.id, last_response_body.first['id']

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the second task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_second.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project.id, last_response_body.first['project_id']
    assert_equal tutorial.id, last_response_body.first['tutorial_id']
    assert_equal task_second.id, last_response_body.first['id']
  end

  def test_task_related_to_task_def_when_multiple_tasks_but_project_is_not_enrolled
    unit = FactoryBot.create(:unit, with_students: false)

    campus = FactoryBot.create(:campus)
    project = FactoryBot.create(:project, unit: unit, campus: campus)

    # Make sure there are no enrolments for the project
    assert_empty project.tutorial_enrolments

    tutorial_stream_first = FactoryBot.create(:tutorial_stream, unit: unit)
    task_def_first = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream_first, target_grade: project.target_grade)
    task_first = project.task_for_task_definition(task_def_first)

    tutorial_stream_second = FactoryBot.create(:tutorial_stream, unit: unit)
    task_def_second = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream_second, target_grade: project.target_grade)
    task_second = project.task_for_task_definition(task_def_second)

    # Reload the unit
    unit.reload

    assert_equal 2, unit.student_tasks.count
    assert_equal task_first, unit.student_tasks.first

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the first task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_first.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project.id, last_response_body.first['project_id']
    assert_nil last_response_body.first['tutorial_id']
    assert_equal task_first.id, last_response_body.first['id']

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the first task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_second.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project.id, last_response_body.first['project_id']
    assert_nil last_response_body.first['tutorial_id']
    assert_equal task_second.id, last_response_body.first['id']
  end

  def test_task_related_to_task_def_when_multiple_tasks_but_project_is_enrolled_for_one
    unit = FactoryBot.create(:unit, with_students: false)

    campus = FactoryBot.create(:campus)
    project = FactoryBot.create(:project, unit: unit, campus: campus)

    # Make sure there are no enrolments for the project
    assert_empty project.tutorial_enrolments

    tutorial_stream_first = FactoryBot.create(:tutorial_stream, unit: unit)
    tutorial_first = FactoryBot.create(:tutorial, unit: unit, tutorial_stream: tutorial_stream_first, campus: campus)
    tutorial_enrolment_first = project.enrol_in(tutorial_first)
    task_def_first = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream_first, target_grade: project.target_grade)
    task_first = project.task_for_task_definition(task_def_first)

    tutorial_stream_second = FactoryBot.create(:tutorial_stream, unit: unit)
    task_def_second = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream_second, target_grade: project.target_grade)
    task_second = project.task_for_task_definition(task_def_second)

    # Reload the unit
    unit.reload

    assert_equal 2, unit.student_tasks.count
    assert_equal task_first, unit.student_tasks.first
    assert_equal task_second, unit.student_tasks.second

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the first task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_first.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project.id, last_response_body.first['project_id']
    assert_equal tutorial_first.id, last_response_body.first['tutorial_id']
    assert_equal task_first.id, last_response_body.first['id']

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the first task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_second.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project.id, last_response_body.first['project_id']
    assert_nil last_response_body.first['tutorial_id'], last_response_body
    assert_equal task_second.id, last_response_body.first['id']
  end

  def test_task_related_to_task_def_when_project_is_enrolled
    unit = FactoryBot.create(:unit, with_students: false)

    campus = FactoryBot.create(:campus)
    project = FactoryBot.create(:project, unit: unit, campus: campus)

    # Make sure there are no enrolments for the project
    assert_empty project.tutorial_enrolments

    tutorial_stream_first = FactoryBot.create(:tutorial_stream, unit: unit)
    tutorial_stream_second = FactoryBot.create(:tutorial_stream, unit: unit)

    tutorial_first = FactoryBot.create(:tutorial, unit: unit, tutorial_stream: tutorial_stream_first, campus: campus)
    tutorial_second = FactoryBot.create(:tutorial, unit: unit, tutorial_stream: tutorial_stream_second, campus: campus)

    assert_not_nil tutorial_first.tutorial_stream
    assert_not_nil tutorial_second.tutorial_stream

    assert_equal tutorial_stream_first, tutorial_first.tutorial_stream
    assert_equal tutorial_stream_second, tutorial_second.tutorial_stream

    # Enrol project in tutorial first and second
    tutorial_enrolment_first = project.enrol_in(tutorial_first)
    tutorial_enrolment_second = project.enrol_in(tutorial_second)

    assert_equal tutorial_first, tutorial_enrolment_first.tutorial
    assert_equal project, tutorial_enrolment_first.project

    assert_equal tutorial_second, tutorial_enrolment_second.tutorial
    assert_equal project, tutorial_enrolment_second.project

    task_def_first = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream_first, target_grade: project.target_grade)
    task_def_second = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream_second, target_grade: project.target_grade)

    task_first = project.task_for_task_definition(task_def_first)
    task_second = project.task_for_task_definition(task_def_second)

    # Reload the unit
    unit.reload

    assert_equal 2, unit.student_tasks.count
    assert_equal task_first, unit.student_tasks.first
    assert_equal task_second, unit.student_tasks.second

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the first task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_first.id}/tasks"

    assert_equal 1, last_response_body.count, last_response_body
    assert_equal project.id, last_response_body.first['project_id']
    assert_equal tutorial_first.id, last_response_body.first['tutorial_id']
    assert_equal task_first.id, last_response_body.first['id']

    # Get the tasks for the second task definition
    add_auth_header_for user: unit.main_convenor_user
    get "/api/units/#{unit.id}/task_definitions/#{task_def_second.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project.id, last_response_body.first['project_id']
    assert_equal tutorial_second.id, last_response_body.first['tutorial_id']
    assert_equal task_second.id, last_response_body.first['id']
  end

  def test_task_related_to_task_def_when_multiple_projects_tasks_and_tutorials
    unit = FactoryBot.create(:unit, with_students: false)

    assert_empty unit.projects
    assert_equal 1, unit.tutorials.count
    assert_equal 2, unit.task_definitions.count
    assert_empty unit.tasks
    assert_empty unit.student_tasks
    assert_empty unit.tutorial_streams

    unit.tutorials.clear
    unit.task_definitions.clear

    # Reload the unit
    unit.reload

    assert_empty unit.tutorials
    assert_empty unit.task_definitions

    campus_first = FactoryBot.create(:campus)
    campus_second = FactoryBot.create(:campus)
    campus_third = FactoryBot.create(:campus)

    # Create students for both campuses
    project_first = FactoryBot.create(:project, unit: unit, campus: campus_first)
    project_second = FactoryBot.create(:project, unit: unit, campus: campus_second)
    project_third = FactoryBot.create(:project, unit: unit, campus: campus_third)

    assert_equal 3, unit.projects.count

    # Make sure no existing enrolments
    assert_empty project_first.tutorial_enrolments
    assert_empty project_second.tutorial_enrolments

    tutorial_stream_first = FactoryBot.create(:tutorial_stream, unit: unit)
    tutorial_stream_second = FactoryBot.create(:tutorial_stream, unit: unit)

    assert_equal 2, unit.tutorial_streams.count

    task_def_first = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream_first, target_grade: project_first.target_grade)
    task_def_second = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream_first, target_grade: project_first.target_grade)
    task_def_third = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream_second, target_grade: project_second.target_grade)
    task_def_fourth = FactoryBot.create(:task_definition, unit: unit, tutorial_stream: tutorial_stream_second, target_grade: project_second.target_grade)

    assert_equal 4, unit.task_definitions.count
    assert_equal 2, tutorial_stream_first.task_definitions.count
    assert_equal 2, tutorial_stream_second.task_definitions.count

    task_first = project_first.task_for_task_definition(task_def_first)
    task_second = project_first.task_for_task_definition(task_def_second)

    task_third = project_second.task_for_task_definition(task_def_first)
    task_fourth = project_second.task_for_task_definition(task_def_third)

    task_fifth = project_third.task_for_task_definition(task_def_first)
    task_sixth = project_third.task_for_task_definition(task_def_fourth)

    # Reload the unit
    unit.reload

    assert_equal 6, unit.tasks.count
    assert_equal 6, unit.student_tasks.count
    assert_equal 2, project_first.tasks.count
    assert_equal 2, project_second.tasks.count
    assert_equal 2, project_third.tasks.count

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the first task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_first.id}/tasks"

    assert_equal 3, last_response_body.count
    assert_includes [project_first.id, project_second.id, project_third.id], last_response_body.first['project_id']
    assert_includes [project_first.id, project_second.id, project_third.id], last_response_body.second['project_id']
    assert_includes [project_first.id, project_second.id, project_third.id], last_response_body.third['project_id']

    assert_includes [task_first.id, task_third.id, task_fifth.id], last_response_body.first['id']
    assert_includes [task_first.id, task_third.id, task_fifth.id], last_response_body.second['id']
    assert_includes [task_first.id, task_third.id, task_fifth.id], last_response_body.third['id']

    assert_nil last_response_body.first['tutorial_id']
    assert_nil last_response_body.first['tutorial_stream_id']

    assert_nil last_response_body.second['tutorial_id']
    assert_nil last_response_body.second['tutorial_stream_id']

    assert_nil last_response_body.third['tutorial_id']
    assert_nil last_response_body.third['tutorial_stream_id']

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the first task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_second.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project_first.id, last_response_body.first['project_id']
    assert_nil last_response_body.first['tutorial_id']
    assert_nil last_response_body.first['tutorial_stream_id']
    assert_equal task_second.id, last_response_body.first['id']

    # Create tutorials
    tutorial_first = FactoryBot.create(:tutorial, unit: unit, tutorial_stream: tutorial_stream_first, campus: campus_first)
    tutorial_second = FactoryBot.create(:tutorial, unit: unit, tutorial_stream: tutorial_stream_second, campus: campus_second)
    tutorial_third = FactoryBot.create(:tutorial, unit: unit, tutorial_stream: nil, campus: campus_third)

    # Enrol projects
    tutorial_enrolment_first = project_first.enrol_in(tutorial_first)
    tutorial_enrolment_second = project_second.enrol_in(tutorial_second)
    tutorial_enrolment_third = project_third.enrol_in(tutorial_third)

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the first task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_first.id}/tasks"

    assert_equal 3, last_response_body.count

    assert_includes [tutorial_first.id, nil, tutorial_third.id], last_response_body.first['tutorial_id']
    assert_includes [tutorial_first.id, nil, tutorial_third.id], last_response_body.second['tutorial_id']
    assert_includes [tutorial_first.id, nil, tutorial_third.id], last_response_body.third['tutorial_id']

    # Tutorial second should not be returned since it is for a different stream
    assert_not_equal tutorial_second.id, last_response_body.first['tutorial_id']
    assert_not_equal tutorial_second.id, last_response_body.second['tutorial_id']
    assert_not_equal tutorial_second.id, last_response_body.third['tutorial_id']

    # task def first belongs to tutorial stream first, so either enrolled in that or match all
    assert_includes [tutorial_stream_first.id, nil], last_response_body.first['tutorial_stream_id']
    assert_includes [tutorial_stream_first.id, nil], last_response_body.second['tutorial_stream_id']
    assert_includes [tutorial_stream_first.id, nil], last_response_body.third['tutorial_stream_id']

    # Add auth_token and username to header
    add_auth_header_for(user: unit.main_convenor_user)

    # Get the tasks for the first task definition
    get "/api/units/#{unit.id}/task_definitions/#{task_def_third.id}/tasks"

    assert_equal 1, last_response_body.count
    assert_equal project_second.id, last_response_body.first['project_id']
    assert_equal tutorial_second.id, last_response_body.first['tutorial_id']
    assert_equal tutorial_stream_second.id, last_response_body.first['tutorial_stream_id']
    assert_equal task_fourth.id, last_response_body.first['id']
  end

  def test_change_draft_learning_summary_upload_requirements
    unit = FactoryBot.create :unit, student_count: 1, task_count: 0
    upload_reqs = [{ 'key' => 'file0', 'name' => 'Draft learning summary', 'type' => 'document' }]
    task_def = FactoryBot.create(:task_definition, unit: unit, upload_requirements: upload_reqs)

    # Set draft learning summary task defintion
    data_to_put = {
      unit: {
        draft_task_definition_id: task_def.id
      }
    }

    add_auth_header_for user: unit.main_convenor_user
    put_json "/api/units/#{unit.id}", data_to_put

    assert_equal 200, last_response.status
    unit.reload
    assert_equal task_def.id, unit.draft_task_definition_id

    # Test change upload requirements to a non-document upload
    data_to_put = {
      task_def: {
        upload_requirements: [{ key: "file0", name: "Code file", type: "code" }].to_json
      }
    }

    put_json "/api/units/#{unit.id}/task_definitions/#{task_def.id}", data_to_put

    assert_equal 403, last_response.status, last_response_body
    task_def.reload
    assert_equal upload_reqs, task_def.upload_requirements

    # Test change upload requirements to multiple files
    data_to_put = {
      task_def: {
        upload_requirements: '[{"key": "file0","name": "Draft learning summary","type": "document"}, {"key": "file1","name": "Code file","type": "code"}]'
      }
    }

    put_json "/api/units/#{unit.id}/task_definitions/#{task_def.id}", data_to_put

    assert_equal 403, last_response.status
    task_def.reload
    assert_equal upload_reqs, task_def.upload_requirements
  end

  def test_task_prerequisites
    unit = FactoryBot.create(:unit, student_count: 1, task_count: 0)
    upload_reqs = [{ 'key' => 'file0', 'name' => 'PDF Report', 'type' => 'document' }]
    task_def1 = FactoryBot.create(:task_definition, unit: unit, upload_requirements: upload_reqs)
    task_def2 = FactoryBot.create(:task_definition, unit: unit, upload_requirements: upload_reqs)

    task_def1.update(target_grade: 0, target_date: Time.zone.today + 1.week)
    task_def2.update(target_grade: 0, target_date: Time.zone.today + 1.week)

    admin = FactoryBot.create(:user, :admin)
    convenor = FactoryBot.create(:user, :convenor)
    tutor = FactoryBot.create(:user, :tutor)
    student = unit.students.first.user

    unit.employ_staff(convenor, Role.convenor)
    unit.employ_staff(tutor, Role.tutor)

    users_can_create = [
      admin,
      convenor
    ]

    users_cant_create = [
      student,
      tutor
    ]

    users_can_create.each do |user|
      add_auth_header_for(user: user)
      data_to_post = {
        prerequisite_id: task_def2.id
      }
      post "/api/units/#{unit.id}/task_definitions/#{task_def1.id}/prerequisites", data_to_post
      assert_equal 201, last_response.status, last_response_body
      assert_equal task_def1.id, last_response_body['task_definition_id']
      assert_equal task_def2.id, last_response_body['prerequisite_id']
      # We didn't pass in a task status, so we expect it to default to complete
      assert_equal 'complete', last_response_body['task_status']

      delete "/api/units/#{unit.id}/task_definitions/#{task_def1.id}/prerequisites/#{task_def2.id}"
      assert_equal 200, last_response.status, last_response_body
    end

    users_cant_create.each do |user|
      add_auth_header_for(user: user)
      data_to_post = {
        prerequisite_id: task_def2.id
      }
      post "/api/units/#{unit.id}/task_definitions/#{task_def1.id}/prerequisites", data_to_post
      assert_equal 403, last_response.status, last_response_body

      delete "/api/units/#{unit.id}/task_definitions/#{task_def1.id}/prerequisites/#{task_def2.id}"
      assert_equal 403, last_response.status, last_response_body
    end
  end

  def test_cannot_delete_task_definition_used_as_a_prerequisite
    unit = FactoryBot.create(:unit, with_students: false, task_count: 0)
    prerequisite = FactoryBot.create(:task_definition, unit: unit, target_grade: 0)
    dependent = FactoryBot.create(:task_definition, unit: unit, target_grade: 0)
    task_prerequisite = TaskPrerequisite.create!(
      task_definition: dependent,
      prerequisite: prerequisite,
      task_status_id: TaskStatus.complete.id
    )

    add_auth_header_for(user: unit.main_convenor_user)
    delete "/api/units/#{unit.id}/task_definitions/#{prerequisite.id}"

    assert_equal 403, last_response.status, last_response_body
    assert_equal "Cannot delete task definition while it is used as a prerequisite. Remove the prerequisite links first.",
                 last_response_body['error']
    assert TaskDefinition.exists?(prerequisite.id)
    assert TaskDefinition.exists?(dependent.id)
    assert TaskPrerequisite.exists?(task_prerequisite.id)
  end

  def test_download_student_submission_jobs
    unit = FactoryBot.create(:unit, student_count: 1, task_count: 2)

    task_def1 = unit.task_definitions.first

    admin = FactoryBot.create(:user, :admin)
    convenor = FactoryBot.create(:user, :convenor)
    tutor = FactoryBot.create(:user, :tutor)
    student = unit.students.first.user

    unit.employ_staff(convenor, Role.convenor)
    unit.employ_staff(tutor, Role.tutor)

    users_can = [
      admin,
      convenor,
      tutor
    ]

    users_cant = [
      student
    ]

    Sidekiq.testing!(:inline) do
      users_can.each do |user|
        add_auth_header_for(user: user)

        get "/api/submission/units/#{unit.id}/task_definitions/#{task_def1.id}/download_submissions/zip"
        assert_equal 200, last_response.status, last_response_body
        assert_not_nil last_response_body['id']

        get "/api/submission/units/#{unit.id}/task_definitions/#{task_def1.id}/student_pdfs/zip"
        assert_equal 200, last_response.status, last_response_body
        assert_not_nil last_response_body['id']
      end

      users_cant.each do |user|
        add_auth_header_for(user: user)

        get "/api/submission/units/#{unit.id}/task_definitions/#{task_def1.id}/student_pdfs/zip"
        assert_equal 403, last_response.status, "#{user.role.name} should not have permission to download student pdfs"

        get "/api/submission/units/#{unit.id}/task_definitions/#{task_def1.id}/student_pdfs/zip"
        assert_equal 403, last_response.status, "#{user.role.name} should not have permission to download student pdfs"
      end
    end
  end

  def test_has_jplag_report_reflects_report_file
    unit = FactoryBot.create(:unit, with_students: false, task_count: 1, stream_count: 0)
    task_def = unit.task_definitions.first
    report_path = FileHelper.task_jplag_report_path(unit, task_def)
    FileUtils.rm_f(report_path)

    add_auth_header_for(user: unit.main_convenor_user)

    assert_not task_def.has_jplag_report?
    get "/api/units/#{unit.id}/task_definitions/#{task_def.id}/has_jplag_report"
    assert_equal 200, last_response.status, last_response_body
    assert_equal false, last_response_body

    FileUtils.mkdir_p(File.dirname(report_path))
    File.binwrite(report_path, 'PK jplag report')

    assert task_def.has_jplag_report?
    get "/api/units/#{unit.id}/task_definitions/#{task_def.id}/has_jplag_report"
    assert_equal 200, last_response.status, last_response_body
    assert_equal true, last_response_body

    FileUtils.rm_f(report_path)

    assert_not task_def.has_jplag_report?
    get "/api/units/#{unit.id}/task_definitions/#{task_def.id}/has_jplag_report"
    assert_equal false, last_response_body
  ensure
    unit&.destroy
  end

  def test_jplag_report_endpoints_are_staff_only
    unit = FactoryBot.create(:unit, student_count: 1, task_count: 1, stream_count: 0)
    task_def = unit.task_definitions.first
    report_path = FileHelper.task_jplag_report_path(unit, task_def)
    FileUtils.mkdir_p(File.dirname(report_path))
    File.binwrite(report_path, 'PK jplag report')

    tutor = FactoryBot.create(:user, :tutor)
    unit.employ_staff(tutor, Role.tutor)

    users_can = [
      FactoryBot.create(:user, :admin),
      unit.main_convenor_user,
      tutor
    ]

    users_cant = [
      unit.students.first.user,
      FactoryBot.create(:user, :student),
      FactoryBot.create(:user, :tutor)
    ]

    users_can.each do |user|
      add_auth_header_for(user: user)

      get "/api/units/#{unit.id}/task_definitions/#{task_def.id}/has_jplag_report"
      assert_equal 200, last_response.status, "#{user.username} should be able to check for a JPLAG report"
      assert_equal true, last_response_body

      get "/api/units/#{unit.id}/task_definitions/#{task_def.id}/jplag_report"
      assert_equal 200, last_response.status, "#{user.username} should be able to download the JPLAG report"
      assert_equal 'PK jplag report', last_response.body
      assert_includes last_response.headers['Content-Disposition'], "#{unit.code}-#{task_def.abbreviation}-jplag-report.jplag"
    end

    users_cant.each do |user|
      add_auth_header_for(user: user)

      get "/api/units/#{unit.id}/task_definitions/#{task_def.id}/has_jplag_report"
      assert_equal 403, last_response.status, "#{user.username} should not be able to check for a JPLAG report"

      get "/api/units/#{unit.id}/task_definitions/#{task_def.id}/jplag_report"
      assert_equal 403, last_response.status, "#{user.username} should not be able to download the JPLAG report"
      assert_not_includes last_response.body, 'PK jplag report'
    end
  ensure
    unit&.destroy
  end

  def test_unit_task_definitions_only_expose_has_jplag_report_to_staff
    unit = FactoryBot.create(:unit, student_count: 1, task_count: 1, stream_count: 0)

    add_auth_header_for(user: unit.main_convenor_user)
    get "/api/units/#{unit.id}"
    assert_equal 200, last_response.status, last_response_body
    assert(last_response_body['task_definitions'].all? { |td| td.key?('has_jplag_report') })

    add_auth_header_for(user: unit.students.first.user)
    get "/api/units/#{unit.id}"
    assert_equal 200, last_response.status, last_response_body
    assert(last_response_body['task_definitions'].none? { |td| td.key?('has_jplag_report') })
  ensure
    unit&.destroy
  end
end
