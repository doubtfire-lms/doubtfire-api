require 'test_helper'

class TasksApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper
  include TestHelpers::TestFileHelper
  include ActiveSupport::Testing::TimeHelpers

  def app
    Rails.application
  end

  def test_submission_upload_rejects_students_before_opening_without_approved_access
    unit = FactoryBot.create(:unit, :single_student, task_count: 1)
    project = unit.active_projects.first
    td = unit.task_definitions.first
    td.update!(submission_opens_on: Date.current + 7.days,
               start_date: Date.current - 1.week,
               target_date: Date.current + 2.weeks,
               upload_requirements: [{ 'key' => 'file0', 'name' => 'Work', 'type' => 'code' }])
    task = project.task_for_task_definition(td)
    endpoint = "/api/projects/#{project.id}/task_def_id/#{td.id}/submission"
    add_auth_header_for(user: project.student)

    # Neither a missing, pending, nor denied request permits an early upload.
    [nil, :pending, :denied].each do |request_state|
      if request_state == :pending
        task.apply_for_submission_access(project.student, 'Please review my early attempt.')
      elsif request_state == :denied
        task.comments.where(type: 'SubmissionComment').first.assess_submission_access(unit.main_convenor_user, false)
      end

      %w[ready_for_feedback need_help assess_in_portfolio].each do |trigger|
        data = with_file('test_files/submissions/program.cs', 'application/json',
                         { trigger: trigger, comment: 'This comment must not be saved.' })

        assert_no_difference ['TaskComment.count', 'TaskSubmission.count', 'AcceptSubmissionJob.jobs.size'] do
          post endpoint, data
          assert_equal 403, last_response.status, "#{request_state.inspect}: #{trigger}: #{last_response_body}"
          assert_equal task.submission_not_open_error, last_response_body['error']
        end
        assert_equal TaskStatus.not_started, task.reload.task_status
        assert_nil task.submission_date
        assert_not task.processing_pdf?
      end
    end
  end

  def test_submission_upload_allows_students_with_approved_early_access
    unit = FactoryBot.create(:unit, :single_student, task_count: 1)
    project = unit.active_projects.first
    td = unit.task_definitions.first
    td.update!(submission_opens_on: Date.current + 7.days,
               start_date: Date.current - 1.week,
               target_date: Date.current + 2.weeks,
               upload_requirements: [{ 'key' => 'file0', 'name' => 'Work', 'type' => 'code' }])
    task = project.task_for_task_definition(td)
    request = task.apply_for_submission_access(project.student, 'Please review my early attempt.')
    request.assess_submission_access(unit.main_convenor_user, true)
    add_auth_header_for(user: project.student)

    data = with_file('test_files/submissions/program.cs', 'application/json', { trigger: 'ready_for_feedback' })
    post "/api/projects/#{project.id}/task_def_id/#{td.id}/submission", data

    assert_equal 201, last_response.status, last_response_body
    assert_equal TaskStatus.ready_for_feedback, task.reload.task_status
  end

  def test_submission_upload_allows_staff_before_opening_without_approval
    unit = FactoryBot.create(:unit, :single_student, task_count: 1)
    project = unit.active_projects.first
    td = unit.task_definitions.first
    td.update!(submission_opens_on: Date.current + 7.days,
               start_date: Date.current - 1.week,
               target_date: Date.current + 2.weeks,
               upload_requirements: [{ 'key' => 'file0', 'name' => 'Work', 'type' => 'code' }])
    task = project.task_for_task_definition(td)
    add_auth_header_for(user: unit.main_convenor_user)

    data = with_file('test_files/submissions/program.cs', 'application/json', { trigger: 'ready_for_feedback' })
    post "/api/projects/#{project.id}/task_def_id/#{td.id}/submission", data

    assert_equal 201, last_response.status, last_response_body
    assert_equal TaskStatus.ready_for_feedback, task.reload.task_status
    assert_not task.submission_access_granted?
  end

  def test_submission_upload_allows_students_when_opening_date_has_arrived_or_is_unset
    [nil, Date.current, Date.current - 1.day].each do |opens_on|
      unit = FactoryBot.create(:unit, :single_student, task_count: 1)
      project = unit.active_projects.first
      td = unit.task_definitions.first
      td.update!(submission_opens_on: opens_on,
                 start_date: Date.current - 1.week,
                 target_date: Date.current + 2.weeks,
                 upload_requirements: [{ 'key' => 'file0', 'name' => 'Work', 'type' => 'code' }])
      task = project.task_for_task_definition(td)
      add_auth_header_for(user: project.student)

      data = with_file('test_files/submissions/program.cs', 'application/json', { trigger: 'ready_for_feedback' })
      post "/api/projects/#{project.id}/task_def_id/#{td.id}/submission", data

      assert_equal 201, last_response.status, "#{opens_on.inspect}: #{last_response_body}"
      assert_equal TaskStatus.ready_for_feedback, task.reload.task_status
    end
  end

  def test_staff_can_request_feedback_using_existing_submission
    unit = FactoryBot.create(:unit, :single_student, task_count: 1)
    task_definition = unit.task_definitions.first
    task_definition.update!(upload_requirements: [{ 'key' => 'file0', 'name' => 'Work', 'type' => 'document' }])
    project = unit.active_projects.first
    task = project.task_for_task_definition(task_definition)
    submitted_at = 2.days.ago
    task.submit(project.user, submitted_at)
    task.update!(task_status: TaskStatus.assess_in_portfolio)
    pdf_path = task.final_pdf_path
    path = "/api/projects/#{project.id}/task_def_id/#{task_definition.id}"

    add_auth_header_for(user: unit.main_convenor_user)
    put path, trigger: 'ready_for_feedback', reuse_existing_submission: true
    assert_equal 409, last_response.status
    assert_equal TaskStatus.assess_in_portfolio, task.reload.task_status

    FileUtils.mkdir_p(File.dirname(pdf_path))
    FileUtils.cp(Rails.root.join('test_files/submissions/1.2P.pdf'), pdf_path)

    submission_count = task.task_submissions.count
    original_submission_date = task.submission_date
    original_pdf = File.binread(pdf_path)
    add_auth_header_for(user: project.user)
    put path, trigger: 'ready_for_feedback', reuse_existing_submission: true
    assert_equal 403, last_response.status
    assert_equal TaskStatus.assess_in_portfolio, task.reload.task_status

    add_auth_header_for(user: unit.main_convenor_user)
    put path, trigger: 'ready_for_feedback', reuse_existing_submission: true
    assert_equal 200, last_response.status, last_response_body
    assert_equal TaskStatus.ready_for_feedback, task.reload.task_status
    assert_equal original_submission_date, task.submission_date
    assert_equal submission_count, task.task_submissions.count
    assert_equal original_pdf, File.binread(pdf_path)

    task.update!(task_status: TaskStatus.redo)
    put path, trigger: 'ready_for_feedback', reuse_existing_submission: true
    assert_equal 200, last_response.status, last_response_body
    assert_equal TaskStatus.ready_for_feedback, task.reload.task_status
    assert_equal original_submission_date, task.submission_date
    assert_equal submission_count, task.task_submissions.count
  ensure
    FileUtils.rm_f(pdf_path) if pdf_path
  end

  def test_task_get
    # The GET we are testing
    unit = FactoryBot.create(:unit, perform_submissions: true)

    # Add username and auth_token to Header
    add_auth_header_for(user: unit.main_convenor_user)

    get "/api/tasks?unit_id=#{unit.id}"
    expected_data = unit.student_tasks.where('task_status_id > ?', 1)

    assert_equal expected_data.count, last_response_body.count

    last_response_body.each_with_index do |r, _i|
      t = Task.find(r['id'])
      assert_json_matches_model t, r, %w[id task_definition_id]
      assert_equal t.status.to_s, r['status']
      tutorial = t.project.tutorial_for(t.task_definition)
      if tutorial.present?
        assert_equal tutorial.id, r['tutorial_id']
        if tutorial.tutorial_stream_id.nil?
          assert_nil r['tutorial_stream_id']
        else
          assert_equal tutorial.tutorial_stream_id, r['tutorial_stream_id']
        end
      else
        assert_nil r['tutorial_id']
        assert_nil r['tutorial_stream_id']
      end
    end
  end

  def test_submission_details_report_the_original_archive_independently_of_the_pdf
    unit = FactoryBot.create(:unit, :single_student, task_count: 1)
    project = unit.active_projects.first
    definition = unit.task_definitions.first
    path = "/api/projects/#{project.id}/task_def_id/#{definition.id}/submission_details"
    add_auth_header_for(user: project.student)

    get path
    assert_equal 200, last_response.status
    assert_equal false, last_response_body.fetch('has_submission_files')

    task = project.task_for_task_definition(definition)
    task.update!(submission_date: 1.day.ago)
    pdf = task.final_pdf_path
    File.write(pdf, '%PDF-1.4 submission')
    get path
    assert_equal true, last_response_body.fetch('has_pdf')
    assert_equal false, last_response_body.fetch('has_submission_files')

    FileUtils.rm_f(pdf)
    archive = task.zip_file_path_for_done_task
    FileUtils.mkdir_p(File.dirname(archive))
    Zip::File.open(archive, create: true) do |zip|
      zip.get_output_stream("#{task.id}/000-code.rb") { |stream| stream.write('puts 42') }
    end
    get path
    assert_equal false, last_response_body.fetch('has_pdf')
    assert_equal true, last_response_body.fetch('has_submission_files')
  ensure
    FileUtils.rm_f(pdf) if pdf
    FileUtils.rm_f(archive) if archive
  end

  def test_get_task_submission_details_creates_session_and_activity
    # Start with a fresh unit and task definition
    unit = FactoryBot.create(:unit, auto_apply_extension_before_deadline: false)
    td = TaskDefinition.new({
                              unit_id: unit.id,
                              tutorial_stream: unit.tutorial_streams.first,
                              name: 'Task past due - for revert',
                              description: 'Task past due',
                              weighting: 4,
                              target_grade: 0,
                              start_date: Time.zone.now - 2.weeks,
                              target_date: Time.zone.now - 1.week,
                              due_date: Time.zone.now + 1.week,
                              abbreviation: 'TaskPastDueForRevert',
                              restrict_status_updates: false,
                              upload_requirements: [],
                              plagiarism_warn_pct: 0.8,
                              is_graded: false,
                              max_quality_pts: 0
                            })
    td.save!

    data_to_post = {
      trigger: 'ready_for_feedback'
    }

    # Get the first student - who now has this task
    project = unit.active_projects.first

    # Track the counts before we make the request
    session_count_before = MarkingSession.count
    activity_count_before = SessionActivity.count

    # Add username and auth_token to Header
    add_auth_header_for(user: unit.main_convenor_user)

    # Make a submission for this student
    post "/api/projects/#{project.id}/task_def_id/#{td.id}/submission", data_to_post
    assert_equal 201, last_response.status

    # Make the request
    get "/api/projects/#{project.id}/task_def_id/#{td.id}/submission_details"

    # Check if counts increased
    session_count_after = MarkingSession.count
    activity_count_after = SessionActivity.count

    # Assert that we created at least one new session and activity
    assert_operator session_count_after, :>, session_count_before, "No new sessions created"
    assert_operator activity_count_after, :>, activity_count_before, "No new activities created"

    # Get the most recent session and activity
    # Since we know they were just created
    session = MarkingSession.last
    activity = SessionActivity.last

    # Now test the associations
    assert_equal unit.id, session.unit_id
    assert_equal activity.marking_session_id, session.id
    assert_equal 'get-submission-details', activity.action

    # Clean up session activities first to avoid foreign key constraint issues
    SessionActivity.delete_all
    MarkingSession.delete_all
  end

  def test_task_get_with_streams
    # The GET we are testing
    unit = FactoryBot.create(:unit, perform_submissions: true, stream_count: 1, campus_count: 2)

    # Add username and auth_token to Header
    add_auth_header_for(user: unit.main_convenor_user)

    get "/api/tasks?unit_id=#{unit.id}"
    expected_data = unit.student_tasks.where('task_status_id > ?', 1)

    assert_equal expected_data.count, last_response_body.count

    last_response_body.each_with_index do |r, _i|
      t = Task.find(r['id'])
      assert_json_matches_model t, r, %w[id task_definition_id]
      assert_equal t.status.to_s, r['status']
      tutorial = t.project.tutorial_for(t.task_definition)
      if tutorial.present?
        assert_equal tutorial.id, r['tutorial_id']
        if tutorial.tutorial_stream_id.nil?
          assert_nil r['tutorial_stream_id']
        else
          assert_equal tutorial.tutorial_stream_id, r['tutorial_stream_id']
        end
      else
        assert_nil r['tutorial_id']
        assert_nil r['tutorial_stream_id']
      end
    end
  end

  def test_time_exceeded_grade
    unit = FactoryBot.create(:unit)
    td = TaskDefinition.new({
                              unit_id: unit.id,
                              tutorial_stream: unit.tutorial_streams.first,
                              name: 'Task past due',
                              description: 'Task past due',
                              weighting: 4,
                              target_grade: 0,
                              start_date: Time.zone.now - 2.weeks,
                              target_date: Time.zone.now - 1.week,
                              abbreviation: 'TaskPastDue',
                              restrict_status_updates: false,
                              upload_requirements: [],
                              plagiarism_warn_pct: 0.8,
                              is_graded: true,
                              max_quality_pts: 0
                            })
    td.save!

    data_to_post = {
      trigger: 'ready_for_feedback'
    }

    project = unit.active_projects.first

    # Add username and auth_token to Header
    add_auth_header_for(user: unit.tutors.first)

    post_json "/api/projects/#{project.id}/task_def_id/#{td.id}/submission", data_to_post

    assert_equal 201, last_response.status

    task = project.task_for_task_definition(td)
    assert_equal(-1, task.grade)
    assert_equal TaskStatus.time_exceeded, task.task_status

    td.destroy
  end

  def test_extension_reverts_time_exceeded
    unit = FactoryBot.create(:unit, auto_apply_extension_before_deadline: false)
    td = TaskDefinition.new({
                              unit_id: unit.id,
                              tutorial_stream: unit.tutorial_streams.first,
                              name: 'Task past due - for revert',
                              description: 'Task past due',
                              weighting: 4,
                              target_grade: 0,
                              start_date: Time.zone.now - 2.weeks,
                              target_date: Time.zone.now - 1.week,
                              due_date: Time.zone.now + 1.week,
                              abbreviation: 'TaskPastDueForRevert',
                              restrict_status_updates: false,
                              upload_requirements: [],
                              plagiarism_warn_pct: 0.8,
                              is_graded: false,
                              max_quality_pts: 0
                            })
    td.save!

    data_to_post = {
      trigger: 'ready_for_feedback'
    }

    # Get the first student - who now has this task
    project = unit.active_projects.first
    tutor = project.tutor_for(td)

    # Add username and auth_token to Header
    add_auth_header_for(user: tutor)

    # Make a submission for this student
    post "/api/projects/#{project.id}/task_def_id/#{td.id}/submission", data_to_post
    assert_equal 201, last_response.status

    # Get the task... check it is now time exceeded
    task = project.task_for_task_definition(td)
    assert_equal TaskStatus.time_exceeded, task.task_status
    assert_equal 2, task.weeks_can_extend
    assert task.can_apply_for_extension?
    assert_not task.submitted_before_due?

    data_to_post = {
      comment: 'Help me!',
      weeks_requested: 2
    }

    # Add username and auth_token to Header
    add_auth_header_for(user: project.student)

    # Apply for an extension
    post "/api/projects/#{project.id}/task_def_id/#{td.id}/request_extension", data_to_post
    assert_equal 201, last_response.status

    # Reload to get new details
    task.reload
    assert_not task.submitted_before_due?

    assert_equal TaskStatus.time_exceeded, task.task_status

    # Grant extension
    comment_id = last_response_body["id"]
    comment = TaskComment.find(comment_id)
    comment.assess_extension(tutor, true)

    # After extension... no more extensions are possible
    task.reload
    assert_equal 0, task.weeks_can_extend
    assert_not task.can_apply_for_extension?
    assert_equal 2, task.extensions
    assert task.submitted_before_due?

    assert_equal TaskStatus.ready_for_feedback, task.task_status

    td.destroy
  end

  def test_extension_reverts_time_exceeded_auto_apply
    unit = FactoryBot.create(:unit)
    td = TaskDefinition.new({
                              unit_id: unit.id,
                              tutorial_stream: unit.tutorial_streams.first,
                              name: 'Task past due - for revert',
                              description: 'Task past due',
                              weighting: 4,
                              target_grade: 0,
                              start_date: Time.zone.now - 2.weeks,
                              target_date: Time.zone.now - 1.week,
                              due_date: Time.zone.now + 1.week,
                              abbreviation: 'TaskPastDueForRevert',
                              restrict_status_updates: false,
                              upload_requirements: [],
                              plagiarism_warn_pct: 0.8,
                              is_graded: false,
                              max_quality_pts: 0
                            })
    td.save!

    data_to_post = {
      trigger: 'ready_for_feedback'
    }

    # Get the first student - who now has this task
    project = unit.active_projects.first
    tutor = project.tutor_for(td)

    # Add username and auth_token to Header
    add_auth_header_for(user: tutor)

    # Make a submission for this student
    post "/api/projects/#{project.id}/task_def_id/#{td.id}/submission", data_to_post
    assert_equal 201, last_response.status

    # Get the task... check it is now time exceeded
    task = project.task_for_task_definition(td)
    assert_equal TaskStatus.time_exceeded, task.task_status
    assert_equal 2, task.weeks_can_extend
    assert task.can_apply_for_extension?
    assert_not task.submitted_before_due?

    data_to_post = {
      comment: 'Help me!',
      weeks_requested: 2
    }

    # Add username and auth_token to Header
    add_auth_header_for(user: project.student)

    # Apply for an extension
    post "/api/projects/#{project.id}/task_def_id/#{td.id}/request_extension", data_to_post
    assert_equal 201, last_response.status

    # After extension... no more extensions are possible
    task.reload
    assert_equal 0, task.weeks_can_extend
    assert_not task.can_apply_for_extension?
    assert_equal 2, task.extensions
    assert task.submitted_before_due?

    assert_equal TaskStatus.ready_for_feedback, task.task_status

    td.destroy
  end

  def test_convenors_tutors_and_admins_can_pin_and_unpin_tasks_students_cannot
    unit = FactoryBot.create(:unit, student_count: 1, task_count: 1, perform_submissions: true)
    task = unit.tasks.first

    convenor = FactoryBot.create(:user, :convenor)
    tutor = FactoryBot.create(:user, :tutor)
    student = FactoryBot.create(:user, :student)
    admin = FactoryBot.create(:user, :admin)

    unit.employ_staff(convenor, Role.convenor)
    unit.employ_staff(tutor, Role.tutor)
    unit.enrol_student(student, FactoryBot.create(:campus))
    assert_nil unit.unit_role_for(admin)

    add_auth_header_for user: convenor

    # Convenor tries to pin task
    post "/api/tasks/#{task.id}/pin"
    assert_equal last_response.status, 201

    # Convenor tries to unpin task
    delete "/api/tasks/#{task.id}/pin"
    assert_equal last_response.status, 200

    add_auth_header_for user: tutor

    # Tutor tries to pin task
    post "/api/tasks/#{task.id}/pin"
    assert_equal last_response.status, 201

    # Tutor tries to unpin task
    delete "/api/tasks/#{task.id}/pin"
    assert_equal last_response.status, 200

    add_auth_header_for user: student

    # Student tries to pin task
    post "/api/tasks/#{task.id}/pin"
    assert_equal 403, last_response.status

    add_auth_header_for user: admin
    # Admin tries to pin task
    post "/api/tasks/#{task.id}/pin"
    assert_equal 201, last_response.status

    delete "/api/tasks/#{task.id}/pin"
    assert_equal 200, last_response.status
  end

  def test_convenors_tutors_can_pin_tasks_of_their_units_only
    unit = FactoryBot.create(:unit, student_count: 1, task_count: 1, perform_submissions: true)
    task = unit.tasks.first

    convenor = FactoryBot.create(:user, :convenor)
    tutor = FactoryBot.create(:user, :tutor)

    unit.employ_staff(convenor, Role.convenor)
    unit.employ_staff(tutor, Role.tutor)

    other_unit = FactoryBot.create(:unit, student_count: 1, task_count: 1, perform_submissions: true)
    other_task = other_unit.tasks.first

    add_auth_header_for user: convenor

    # Convenor tries to pin task of unit that they are assigned to
    post "/api/tasks/#{task.id}/pin"
    assert_equal last_response.status, 201

    # Tutor tries to pin task of unit that they are assigned to
    add_auth_header_for user: tutor
    post "/api/tasks/#{task.id}/pin"
    assert_equal last_response.status, 201

    # Convenor tries to pin task of unit that they are not assigned to
    add_auth_header_for user: convenor
    post "/api/tasks/#{other_task.id}/pin"
    assert_equal last_response.status, 403

    # Tutor tries to pin task of unit that they are not assigned to
    add_auth_header_for user: tutor
    post "/api/tasks/#{other_task.id}/pin"
    assert_equal last_response.status, 403
  end

  def test_tasks_for_inbox_include_pinned_status
    unit = FactoryBot.create(:unit, task_count: 2)

    s = unit.active_projects.first
    td1 = unit.task_definitions.first

    task1 = s.task_for_task_definition td1

    tutor = FactoryBot.create(:user, :tutor)
    unit.employ_staff(tutor, Role.tutor)

    task1.add_text_comment s.student, "Message"

    # Tutor pins task 1
    add_auth_header_for user: tutor
    post "/api/tasks/#{task1.id}/pin"

    assert TaskPin.find_by user: tutor, task: task1

    # Tutor retrieves task inbox
    get "/api/units/#{unit.id}/tasks/inbox"

    # Assert that task1 is pinned, task2 isn't
    assert last_response_body.count == 1
    assert last_response_body[0]['pinned']
  end

  def test_can_submit_ipynb
    unit = FactoryBot.create(:unit, :single_student, task_count: 0)
    td = TaskDefinition.create!({
                                  unit_id: unit.id,
                                  tutorial_stream: unit.tutorial_streams.first,
                                  name: 'Code task',
                                  description: 'Code task',
                                  weighting: 4,
                                  target_grade: 0,
                                  start_date: Time.zone.now - 2.weeks,
                                  target_date: Time.zone.now + 1.week,
                                  abbreviation: 'CodeTask',
                                  restrict_status_updates: false,
                                  upload_requirements: [{ "key" => 'file0', "name" => 'Shape Class', "type" => 'code' }],
                                  plagiarism_warn_pct: 0.8,
                                  is_graded: true,
                                  max_quality_pts: 0
                                })

    project = unit.active_projects.first

    # Add username and auth_token to Header
    add_auth_header_for(user: project.user)

    data_to_post = {
      trigger: 'ready_for_feedback'
    }

    data_to_post = with_file('test_files/submissions/vectorial_graph.ipynb', 'application/json', data_to_post)

    post "/api/projects/#{project.id}/task_def_id/#{td.id}/submission", data_to_post

    assert_equal 201, last_response.status, last_response_body

    task = project.task_for_task_definition(td)
    assert task.convert_submission_to_pdf(log_to_stdout: false)
    assert task.ready_for_feedback?
    assert task.has_done_file?
    assert_includes PDF::Reader.new(task.final_pdf_path).pages.last.text, 'BMI:'

    unit.destroy
  end

  def test_invalid_latex_in_ipynb
    unit = FactoryBot.create(:unit, :single_student, task_count: 0)
    td = TaskDefinition.create!({
                                  unit_id: unit.id,
                                  tutorial_stream: unit.tutorial_streams.first,
                                  name: 'Code task',
                                  description: 'Code task',
                                  weighting: 4,
                                  target_grade: 0,
                                  start_date: Time.zone.now - 2.weeks,
                                  target_date: Time.zone.now + 1.week,
                                  abbreviation: 'CodeTask',
                                  restrict_status_updates: false,
                                  upload_requirements: [{ "key" => 'file0', "name" => 'Shape Class', "type" => 'code' }],
                                  plagiarism_warn_pct: 0.8,
                                  is_graded: true,
                                  max_quality_pts: 0
                                })

    project = unit.active_projects.first

    # Add username and auth_token to Header
    add_auth_header_for(user: project.user)

    data_to_post = {
      trigger: 'ready_for_feedback'
    }

    data_to_post = with_file('test_files/submissions/invalid_notebook.ipynb', 'application/json', data_to_post)

    post "/api/projects/#{project.id}/task_def_id/#{td.id}/submission", data_to_post

    assert_equal 201, last_response.status, last_response_body

    task = project.task_for_task_definition(td)
    assert task.convert_submission_to_pdf(log_to_stdout: true)
    assert FileHelper.validate_pdf(task.final_pdf_path)[:valid]

    unit.destroy
  end

  def test_download_task_pdf
    unit = FactoryBot.create(:unit, :single_student, task_count: 0)
    td = TaskDefinition.create!({
                                  unit_id: unit.id,
                                  tutorial_stream: unit.tutorial_streams.first,
                                  name: 'Code task',
                                  description: 'Code task',
                                  weighting: 4,
                                  target_grade: 0,
                                  start_date: Time.zone.now - 2.weeks,
                                  target_date: Time.zone.now + 1.week,
                                  abbreviation: 'CodeTask',
                                  restrict_status_updates: false,
                                  upload_requirements: [{ "key" => 'file0', "name" => 'Shape Class', "type" => 'code' }],
                                  plagiarism_warn_pct: 0.8,
                                  is_graded: true,
                                  max_quality_pts: 0
                                })

    project = unit.active_projects.first
    task = project.task_for_task_definition(td)

    # Add username and auth_token to Header
    add_auth_header_for(user: project.user)

    get "/api/projects/#{project.id}/task_def_id/#{td.id}/submission"

    assert_equal 200, last_response.status
    assert_equal File.size(Rails.root.join('public/resources/FileNotFound.pdf')), last_response.length

    dir = FileHelper.student_work_dir(:new, task, true)

    get "/api/projects/#{project.id}/task_def_id/#{td.id}/submission"

    assert_equal 200, last_response.status
    assert_equal File.size(Rails.root.join('public/resources/AwaitingProcessing.pdf')), last_response.length

    FileUtils.rm_r dir

    src_file = Rails.root.join('test_files/submissions/1.2P.pdf')
    FileUtils.cp src_file, task.final_pdf_path

    get "/api/projects/#{project.id}/task_def_id/#{td.id}/submission"

    assert_equal 200, last_response.status
    assert_equal File.size(src_file), last_response.length

    unit.destroy
  end

  def test_cant_submit_until_prerequisites_submitted
    # Create a unit and two task definitions
    unit = FactoryBot.create(:unit, student_count: 1, task_count: 2)
    td1 = unit.task_definitions.first
    td2 = unit.task_definitions.second
    project = unit.active_projects.first

    task = project.task_for_task_definition(td2)

    td1.update(
      upload_requirements: [{ "key" => 'file0', "name" => 'Shape Class', "type" => 'code' }],
      target_grade: 0, # Pass
      start_date: Time.zone.now - 2.weeks,
      target_date: Time.zone.now + 1.week
    )

    td2.update(
      upload_requirements: [{ "key" => 'file0', "name" => 'Shape Class', "type" => 'code' }],
      target_grade: 3, # HD
      start_date: Time.zone.now - 2.weeks,
      target_date: Time.zone.now + 1.week
    )

    # Create a prerequisite on the second taskDef that adds the first taskDef as a prereq
    prereq = TaskPrerequisite.create!(
      task_definition: td2, # Before you can submit td2...
      prerequisite: td1, # You need to submit td1
      task_status_id: TaskStatus.ready_for_feedback.id
    )

    assert prereq.valid?

    # Add username and auth_token to Header
    add_auth_header_for(user: project.user)

    data_to_post = {
      trigger: 'ready_for_feedback'
    }

    data_to_post = with_file('test_files/submissions/program.cs', 'application/json', data_to_post)

    # Attempt to make a submission that has an unsubmitted prerequisite
    post "/api/projects/#{project.id}/task_def_id/#{td2.id}/submission", data_to_post
    assert_equal 409, last_response.status, last_response_body
    task = project.task_for_task_definition(td2)
    # Ensure the submission was denied
    assert_equal TaskStatus.not_started, task.task_status
    assert_equal last_response_body['error'], "Cannot submit this task until prerequisite '#{td1.abbreviation}' has been submitted"

    prereq.update(task_status_id: TaskStatus.discuss.id)
    post "/api/projects/#{project.id}/task_def_id/#{td2.id}/submission", data_to_post
    assert_equal 409, last_response.status, last_response_body
    task.reload
    # Ensure the submission was denied
    assert_equal TaskStatus.not_started, task.task_status
    assert_equal last_response_body['error'], "Cannot submit this task until prerequisite '#{td1.abbreviation}' has been discussed"

    prereq.update(task_status_id: TaskStatus.demonstrate.id)
    post "/api/projects/#{project.id}/task_def_id/#{td2.id}/submission", data_to_post
    assert_equal 409, last_response.status, last_response_body
    task.reload
    # Ensure the submission was denied
    assert_equal TaskStatus.not_started, task.task_status
    assert_equal last_response_body['error'], "Cannot submit this task until prerequisite '#{td1.abbreviation}' has been demonstrated"

    prereq.update(task_status_id: TaskStatus.complete.id)
    post "/api/projects/#{project.id}/task_def_id/#{td2.id}/submission", data_to_post
    assert_equal 409, last_response.status, last_response_body
    task.reload
    # Ensure the submission was denied
    assert_equal TaskStatus.not_started, task.task_status
    assert_equal last_response_body['error'], "Cannot submit this task until prerequisite '#{td1.abbreviation}' has been completed"

    prereq.update(task_status_id: TaskStatus.ready_for_feedback.id)

    # Use a direct status change here to avoid waiting for submission processing.
    task1 = project.task_for_task_definition(td1)
    task1.submit(project.user)
    assert_equal TaskStatus.ready_for_feedback, task1.task_status

    # Re-attempt to make a submission (Prerequisite status is ready for feedback, expecting complete)
    post "/api/projects/#{project.id}/task_def_id/#{td2.id}/submission", data_to_post
    assert_equal 201, last_response.status, last_response_body
    task.reload
    assert_equal TaskStatus.ready_for_feedback, task.task_status

    prereq.destroy
    unit.destroy
  end

  def test_cant_set_upload_free_task_ready_for_feedback_until_prerequisites_met
    unit = FactoryBot.create(:unit, student_count: 1, task_count: 2)
    prerequisite_definition, task_definition = unit.task_definitions.first(2)
    prerequisite_definition.update!(target_grade: 0)
    task_definition.update!(
      target_grade: 3,
      upload_requirements: [],
      start_date: Time.zone.now - 2.weeks,
      target_date: Time.zone.now + 1.week
    )
    project = unit.active_projects.first
    task = project.task_for_task_definition(task_definition)
    prerequisite_task = project.task_for_task_definition(prerequisite_definition)
    prerequisite = TaskPrerequisite.create!(
      task_definition: task_definition,
      prerequisite: prerequisite_definition,
      task_status_id: TaskStatus.ready_for_feedback.id
    )

    add_auth_header_for(user: project.user)
    path = "/api/projects/#{project.id}/task_def_id/#{task_definition.id}"

    put path, { trigger: 'ready_for_feedback' }
    assert_equal 409, last_response.status
    assert_equal "Cannot submit this task until prerequisite '#{prerequisite_definition.abbreviation}' has been submitted",
                 last_response_body['error']
    assert_equal TaskStatus.not_started, task.reload.task_status

    prerequisite.update!(task_status_id: TaskStatus.complete.id)
    prerequisite_task.update!(task_status: TaskStatus.ready_for_feedback)

    put path, { trigger: 'ready_for_feedback' }
    assert_equal 409, last_response.status
    assert_equal "Cannot submit this task until prerequisite '#{prerequisite_definition.abbreviation}' has been completed",
                 last_response_body['error']
    assert_equal TaskStatus.not_started, task.reload.task_status

    prerequisite_task.update!(task_status: TaskStatus.complete)

    put path, { trigger: 'ready_for_feedback' }
    assert_equal 200, last_response.status
    assert_equal TaskStatus.ready_for_feedback, task.reload.task_status
  end

  def test_prerequisites_task_status
    # Create a unit and two task definitions
    unit = FactoryBot.create(:unit, student_count: 1, task_count: 10)
    td1 = unit.task_definitions.first
    td2 = unit.task_definitions.second

    td1.update(
      upload_requirements: [{ "key" => 'file0', "name" => 'Shape Class', "type" => 'code' }],
      target_grade: 0, # Pass
      start_date: Time.zone.now - 2.weeks,
      target_date: Time.zone.now + 1.week
    )

    td2.update(
      upload_requirements: [{ "key" => 'file0', "name" => 'Shape Class', "type" => 'code' }],
      target_grade: 3, # HD
      start_date: Time.zone.now - 2.weeks,
      target_date: Time.zone.now + 1.week
    )

    project = unit.active_projects.first

    # Create a prerequisite on the second taskDef that adds the first taskDef as a prereq
    prereq = TaskPrerequisite.create!(
      task_definition: td2, # Before you can submit td2...
      prerequisite: td1, # You need to submit td1
      task_status_id: TaskStatus.ready_for_feedback.id
    )

    assert prereq.valid?

    tests = [
      {
        prerequisite_status: TaskStatus.ready_for_feedback,
        required_status: TaskStatus.ready_for_feedback
      },
      {
        prerequisite_status: TaskStatus.discuss,
        required_status: TaskStatus.discuss
      },
      {
        prerequisite_status: TaskStatus.demonstrate,
        required_status: TaskStatus.demonstrate
      },
      {
        prerequisite_status: TaskStatus.discuss,
        required_status: TaskStatus.demonstrate
      },
      {
        prerequisite_status: TaskStatus.demonstrate,
        required_status: TaskStatus.discuss
      },
      {
        prerequisite_status: TaskStatus.complete,
        required_status: TaskStatus.complete
      },
      {
        prerequisite_status: TaskStatus.complete,
        required_status: TaskStatus.ready_for_feedback
      },
      {
        prerequisite_status: TaskStatus.discuss,
        required_status: TaskStatus.ready_for_feedback
      }
    ]

    prereq_task = project.task_for_task_definition(td1)
    task = project.task_for_task_definition(td2)

    tests.each do |test|
      prereq.update!(task_status_id: test[:required_status].id)
      prereq_task.update!(task_status_id: test[:prerequisite_status].id)
      task.update!(task_status_id: TaskStatus.not_started.id, submission_date: nil)

      task.submit(project.user)
      task.reload
      assert_equal TaskStatus.ready_for_feedback, task.task_status
    end

    prereq.destroy
    unit.destroy
  end

  def test_check_in_comment
    unit = FactoryBot.create(:unit, :single_student, task_count: 0)
    td = TaskDefinition.create!({
                                  unit_id: unit.id,
                                  tutorial_stream: unit.tutorial_streams.first,
                                  name: 'Code task',
                                  description: 'Code task',
                                  weighting: 4,
                                  target_grade: 0,
                                  start_date: Time.zone.now - 2.weeks,
                                  target_date: Time.zone.now + 1.week,
                                  abbreviation: 'CodeTask',
                                  restrict_status_updates: false,
                                  upload_requirements: [{ "key" => 'file0', "name" => 'Shape Class', "type" => 'code' }],
                                  plagiarism_warn_pct: 0.8,
                                  is_graded: true,
                                  max_quality_pts: 0
                                })

    project = unit.active_projects.first
    task = project.task_for_task_definition(td)

    student = project.student
    tutor = unit.tutors.first

    # Ensure student can not add this type of comment
    add_auth_header_for(user: student)
    post "/api/projects/#{project.id}/task_def_id/#{td.id}/check_in"
    assert_equal 403, last_response.status

    # Ensure not comment was created
    lc = task.comments.last
    assert lc.nil?

    # Ensure tutor can add this type of comment
    add_auth_header_for(user: tutor)
    post "/api/projects/#{project.id}/task_def_id/#{td.id}/check_in"
    assert_equal 201, last_response.status

    lc = task.comments.last

    # Ensure comment was created
    assert_not lc.nil?
    assert lc.valid?
    assert "Checked In", lc.comment
    assert TaskCheckedInComment, lc.type
  end

  def test_requires_discussion_blocks_complete_until_discussed_comment_added
    unit = FactoryBot.create(:unit, :single_student, task_count: 0)
    td = TaskDefinition.create!({
                                  unit_id: unit.id,
                                  tutorial_stream: unit.tutorial_streams.first,
                                  name: 'Discussion required task',
                                  description: 'Task that requires discussion before complete',
                                  weighting: 4,
                                  target_grade: 0,
                                  start_date: Time.zone.now - 2.weeks,
                                  target_date: Time.zone.now + 1.week,
                                  abbreviation: 'DiscussReqTask',
                                  restrict_status_updates: false,
                                  requires_discussion: true,
                                  upload_requirements: [],
                                  plagiarism_warn_pct: 0.8,
                                  is_graded: false,
                                  max_quality_pts: 0
                                })

    project = unit.active_projects.first
    task = project.task_for_task_definition(td)
    tutor = unit.tutors.first

    add_auth_header_for(user: tutor)

    put "/api/projects/#{project.id}/task_def_id/#{td.id}", { trigger: 'complete' }
    assert_equal 403, last_response.status
    assert_equal 'This task must be discussed in class before it can be marked complete.', last_response_body['error']
    task.reload
    assert_not_equal TaskStatus.complete, task.task_status

    put "/api/projects/#{project.id}/task_def_id/#{td.id}", { discussed: true }
    assert_equal 200, last_response.status
    task.reload
    discussed_comment = task.comments.last
    assert_not_nil discussed_comment
    assert_instance_of TaskDiscussedComment, discussed_comment
    assert_equal 'discussed_in_class', discussed_comment.content_type

    put "/api/projects/#{project.id}/task_def_id/#{td.id}", { discussed: true }
    assert_equal 200, last_response.status
    task.reload
    assert_equal 1, task.comments.where(content_type: 'discussed_in_class').count

    task.add_text_comment(tutor, 'Manual tutor feedback')

    put "/api/projects/#{project.id}/task_def_id/#{td.id}", { discussed: true }
    assert_equal 200, last_response.status
    task.reload
    assert_equal 2, task.comments.where(content_type: 'discussed_in_class').count

    put "/api/projects/#{project.id}/task_def_id/#{td.id}", { trigger: 'complete' }
    assert_equal 200, last_response.status
    task.reload
    assert_equal TaskStatus.complete, task.task_status
  end

  def test_complete_with_discussed_only_keeps_comment_when_transition_succeeds
    unit = FactoryBot.create(:unit, :single_student, task_count: 0)
    td = TaskDefinition.create!({
                                  unit_id: unit.id,
                                  tutorial_stream: unit.tutorial_streams.first,
                                  name: 'Discussion required task',
                                  description: 'Task that requires discussion before complete',
                                  weighting: 4,
                                  target_grade: 0,
                                  start_date: Time.zone.now - 2.weeks,
                                  target_date: Time.zone.now + 1.week,
                                  abbreviation: 'DiscussReqAtomicTask',
                                  restrict_status_updates: false,
                                  requires_discussion: true,
                                  upload_requirements: [],
                                  plagiarism_warn_pct: 0.8,
                                  is_graded: false,
                                  max_quality_pts: 0
                                })

    project = unit.active_projects.first
    task = project.task_for_task_definition(td)
    tutor = unit.tutors.first

    add_auth_header_for(user: tutor)

    task.add_discussed_comment(tutor)

    put "/api/projects/#{project.id}/task_def_id/#{td.id}", { trigger: 'complete', discussed: true }
    assert_equal 403, last_response.status
    task.reload
    assert_not_equal TaskStatus.complete, task.task_status
    assert_equal 1, task.comments.where(content_type: 'discussed_in_class').count

    task.add_text_comment(tutor, 'Manual tutor feedback')

    put "/api/projects/#{project.id}/task_def_id/#{td.id}", { trigger: 'complete', discussed: true }
    assert_equal 200, last_response.status
    task.reload
    assert_equal TaskStatus.complete, task.task_status
    assert_equal 2, task.comments.where(content_type: 'discussed_in_class').count
  end

  def test_require_comment_for_feedback_submission_assess_in_portfolio
    unit = FactoryBot.create(:unit, student_count: 1, task_count: 2)
    td1 = unit.task_definitions.first
    project = unit.active_projects.first

    td1.update!(
      upload_requirements: [{ "key" => 'file0', "name" => 'Shape Class', "type" => 'code' }],
      target_grade: 0, # Pass
      start_date: Time.zone.now - 2.weeks,
      target_date: Time.zone.now + 1.week,
      assess_in_portfolio_only: false
    )

    task = project.task_for_task_definition(td1)

    add_auth_header_for(user: project.user)

    # Use a direct submit here so the test can focus on the comment requirement.
    task.submit(project.user)
    task.reload
    assert_equal TaskStatus.ready_for_feedback, task.task_status

    task.update!(task_status: TaskStatus.not_started, submission_date: nil)

    td1.update(assess_in_portfolio_only: true)

    # Make a submission where a comment is required
    post "/api/projects/#{project.id}/task_def_id/#{td1.id}/submission",
         with_file('test_files/submissions/program.cs', 'application/json', {
                     trigger: 'ready_for_feedback'
                   })
    assert_equal 422, last_response.status, last_response_body
    task.reload
    assert_equal TaskStatus.not_started, task.task_status

    comment = 'I would like feedback with my code..'

    # Make a submission with comment
    post "/api/projects/#{project.id}/task_def_id/#{td1.id}/submission",
         with_file('test_files/submissions/program.cs', 'application/json', {
                     trigger: 'ready_for_feedback',
                     comment: comment
                   })
    assert_equal 201, last_response.status, last_response_body
    task.reload
    assert_equal TaskStatus.ready_for_feedback, task.task_status

    status_comment = task.comments.last
    text_comment = task.comments.second_to_last

    assert_not status_comment.nil?
    assert_not text_comment.nil?

    assert_equal TaskStatus.ready_for_feedback.name, status_comment.comment
    assert_equal comment, text_comment.comment
  end

  def test_resubmission_doesnt_change_submission_date
    Sidekiq.testing!(:inline) do
      unit = FactoryBot.create(
        :unit,
        with_students: false,
        student_count: 0,
        task_count: 0,
        tutorials: 0,
        stream_count: 0,
        staff_count: 0,
        campus_count: 0,
        outcome_count: 0
      )
      tutor = FactoryBot.create(:user, :tutor)

      unit_role = unit.employ_staff(tutor, Role.tutor)
      tutorial_stream = FactoryBot.create(:tutorial_stream, unit: unit)
      tutorial = FactoryBot.create(:tutorial, unit: unit, tutorial_stream: tutorial_stream, campus: nil, unit_role: unit_role)
      td = FactoryBot.create(
        :task_definition,
        unit: unit,
        tutorial_stream: tutorial_stream,
        target_grade: 0,
        outcome_count: 0
      )
      td.update!(
        target_date: Time.zone.today + 1.week,
        due_date: Time.zone.today + 1.week
      )

      student1 = FactoryBot.create(:user, :student)
      student2 = FactoryBot.create(:user, :student)

      project1 = unit.enrol_student(student1, nil)
      project2 = unit.enrol_student(student2, nil)

      project1.enrol_in(tutorial)
      project2.enrol_in(tutorial)

      task1 = project1.task_for_task_definition(td)
      task2 = project2.task_for_task_definition(td)

      tasks = unit.tasks_for_task_inbox(tutor, false)

      assert tasks.to_a.empty?

      # Submit a task before the due date (student 1)
      task1.submit(student1)

      travel 10.minutes

      # Submit a task before the due date (student 2)
      task2.submit(student2)

      tasks = unit.tasks_for_task_inbox(tutor, false)

      assert_equal TaskStatus.ready_for_feedback, task1.task_status
      assert_equal TaskStatus.ready_for_feedback, task2.task_status

      assert_equal 2, tasks.to_a.count

      assert_equal project1.id, tasks.first.project.id, "First task in inbox should be project1's task"
      assert_equal project2.id, tasks.second.project.id, "Second task in inbox should be project2's task"

      assert task2.submission_date > task1.submission_date
      original_submission_date = task1.submission_date

      # Submit the task again, ensure the submission_date hasn't changed (student1)
      travel 10.minutes

      task1.submit(student1)

      tasks = unit.tasks_for_task_inbox(tutor, false)

      assert_equal project1.id, tasks.first.project.id, "First task in inbox should be project1's task"
      assert_equal project2.id, tasks.second.project.id, "Second task in inbox should be project2's task"

      task1.reload
      assert task2.submission_date > task1.submission_date
      assert_equal original_submission_date, task1.submission_date
      assert_equal TaskStatus.ready_for_feedback, task1.task_status

      # Submit the task again later, ensure the submission_date hasn't changed (student1)
      travel 2.days

      task1.submit(student1)

      tasks = unit.tasks_for_task_inbox(tutor, false)

      assert_equal project1.id, tasks.first.project.id, "First task in inbox should be project1's task"
      assert_equal project2.id, tasks.second.project.id, "Second task in inbox should be project2's task"

      task1.reload
      assert task2.submission_date > task1.submission_date
      assert_equal original_submission_date, task1.submission_date
      assert_equal TaskStatus.ready_for_feedback, task1.task_status

      task1.update(task_status_id: TaskStatus.fix_and_resubmit.id)

      # Submit the task again, now expecting submission date to update
      travel 10.minutes

      task1.submit(student1)
      task1.reload
      assert_equal TaskStatus.ready_for_feedback, task1.task_status

      tasks = unit.tasks_for_task_inbox(tutor, false)

      assert_operator tasks.to_a.count, :>=, 2, "Expected 2 or more tasks in tutors inbox"
      assert_equal project2.id, tasks.first.project.id, "First task in inbox should be project1's task"
      assert_equal project1.id, tasks.second.project.id, "Second task in inbox should be project2's task"

      task1.reload
      assert task1.submission_date > task2.submission_date
      assert task1.submission_date > original_submission_date
    end
  end

  def test_task_target_date_permissions
    unit = FactoryBot.create(:unit, task_count: 2, student_count: 1)
    # tutor = FactoryBot.create(:user, :tutor)
    # convenor = FactoryBot.create(:user, :convenor)

    # convenor_role = unit.employ_staff(convenor, Role.convenor)
    # tutor_role = unit.employ_staff(tutor, Role.tutor)

    td = unit.task_definitions.first

    original_start_date = Time.zone.today
    original_end_date = Time.zone.today + 1.day
    td.update!(target_date: original_end_date, start_date: original_start_date)
    assert_not td.nil?

    student1 = FactoryBot.create(:user, :student)

    project1 = unit.enrol_student(student1, nil)
    task = project1.task_for_task_definition(td)

    assert_equal original_end_date, task.due_date

    unit.update!(allow_flexible_dates: false)

    new_start_date = Time.zone.today + 2.days
    new_end_date = Time.zone.today + 4.days

    add_auth_header_for(user: student1)

    put "/api/projects/#{project1.id}/task_def_id/#{td.id}/target_dates", {
      target_start_date: new_start_date,
      target_due_date: new_end_date
    }

    assert_equal 403, last_response.status
    assert_equal original_end_date, task.due_date

    unit.update!(allow_flexible_dates: true)

    put "/api/projects/#{project1.id}/task_def_id/#{td.id}/target_dates"
    assert_equal 400, last_response.status # target_start_date and target_due_date are required

    put "/api/projects/#{project1.id}/task_def_id/#{td.id}/target_dates", {
      target_start_date: new_start_date,
      target_due_date: new_end_date
    }
    assert_equal 200, last_response.status

    task.reload
    assert_equal new_start_date, task.target_start_date
    assert_equal new_end_date, task.target_due_date
    assert task.comments.last.attention_none?

    put "/api/projects/#{project1.id}/reset_target_dates"
    assert_equal 200, last_response.status
    task.reload
    assert_nil task.target_start_date
    assert_nil task.target_due_date
    assert task.comments.last.attention_none?

    unit.update!(allow_flexible_dates: false)
  end

  def test_claim_overflow_task_requires_write_access_and_creates_analytics_log
    travel_to Time.zone.parse('2026-04-15 10:30:00 UTC') do
      unit = create(
        :unit,
        student_count: 1,
        unenrolled_student_count: 0,
        part_enrolled_student_count: 0,
        inactive_student_count: 0,
        task_count: 1,
        stream_count: 0,
        tutorials: 1
      )
      original_tutor = create(:user, :tutor)
      original_tutor_role = unit.employ_staff(original_tutor, Role.tutor)
      unit.tutorials.first.update!(unit_role: original_tutor_role)

      claiming_tutor = create(:user, :tutor)
      claiming_role = unit.employ_staff(claiming_tutor, Role.tutor)
      claiming_role.update!(can_mark_overflow_tasks: true, observer_only: true)

      project = unit.active_projects.first
      task_definition = unit.task_definitions.first
      task = project.task_for_task_definition(task_definition)
      task.update!(submission_date: 12.days.ago)

      add_auth_header_for(user: claiming_tutor)

      endpoint = "/api/projects/#{project.id}/task_def_id/#{task_definition.id}/claim_overflow_task"
      assert_no_difference ['OverflowTaskClaim.count', 'OverflowTaskClaimLog.count'] do
        post endpoint
        assert_equal 403, last_response.status, last_response_body
      end

      claiming_role.update!(observer_only: false)
      assert_difference('OverflowTaskClaim.count', 1) do
        assert_difference('OverflowTaskClaimLog.count', 1) do
          post endpoint
        end
      end

      assert_equal 201, last_response.status

      claim_log = OverflowTaskClaimLog.order(:id).last
      assert_equal unit, claim_log.unit
      assert_equal task, claim_log.task
      assert_equal claiming_role, claim_log.claimed_by_unit_role
      assert_equal claiming_tutor, claim_log.claimed_by_user
      assert_equal original_tutor, claim_log.original_tutor_user
      assert_equal project.student, claim_log.student_user
      assert_equal 12, claim_log.days_awaiting_feedback
      assert_equal Time.zone.now, claim_log.claimed_at
    end
  end

  def test_student_cannot_grade_own_task
    unit = FactoryBot.create(:unit, :single_student, task_count: 0)
    td = TaskDefinition.create!({
                                  unit_id: unit.id,
                                  tutorial_stream: unit.tutorial_streams.first,
                                  name: 'Graded task',
                                  description: 'Task graded by staff',
                                  weighting: 4,
                                  target_grade: 0,
                                  start_date: Time.zone.now - 2.weeks,
                                  target_date: Time.zone.now + 1.week,
                                  abbreviation: 'GradedTask',
                                  restrict_status_updates: false,
                                  upload_requirements: [],
                                  plagiarism_warn_pct: 0.8,
                                  is_graded: true,
                                  max_quality_pts: 0
                                })

    project = unit.active_projects.first
    top_grade = unit.grade_definitions.map { |definition| definition['value'] }.max

    add_auth_header_for(user: project.student)

    put "/api/projects/#{project.id}/task_def_id/#{td.id}", { grade: top_grade }

    assert_equal 403, last_response.status, last_response_body
    assert_nil Task.find_by(project: project, task_definition: td)&.grade
  end

  def test_refresh_task_includes_unread_comment_count
    unit = FactoryBot.create(:unit, student_count: 1, task_count: 1, stream_count: 0)
    project = unit.projects.first
    td = unit.task_definitions.first
    project.task_for_task_definition(td).add_text_comment(unit.main_convenor_user, 'Hello')

    add_auth_header_for(user: project.student)
    get "/api/projects/#{project.id}/refresh_tasks/#{td.id}"

    assert_equal 200, last_response.status, last_response_body
    assert_equal td.id, last_response_body['task_definition_id']
    assert_equal 1, last_response_body['num_new_comments']
    assert_not last_response_body.key?('completion_date'), 'nil dates must be omitted, not sent as null'
  end
end
