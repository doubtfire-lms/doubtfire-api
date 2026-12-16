require 'test_helper'

class MarkingSessionsApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper
  include ActiveSupport::Testing::TimeHelpers

  def app
    Rails.application
  end

  def setup
    @unit = FactoryBot.create(:unit)
    @tutor = FactoryBot.create(:user, :tutor)
    @convenor = FactoryBot.create(:user, :convenor)
    @student = FactoryBot.create(:user, :student)
    @project = FactoryBot.create(:project, unit: @unit, user: @student)
    @task = FactoryBot.create(:task, project: @project)
    @unit.employ_staff(@tutor, Role.tutor)
    @unit.employ_staff(@convenor, Role.convenor)
    @marking_session = FactoryBot.create(:marking_session,
                                         user: @tutor,
                                         unit: @unit,
                                         ip_address: '127.0.0.1',
                                         start_time: 1.hour.ago,
                                         end_time: Time.zone.now)
  end

  def test_marking_session_permissions
    unit = FactoryBot.create(:unit, student_count: 2, task_count: 2)

    project = unit.projects.first
    td = unit.task_definitions.first
    student = unit.projects.first.user
    tutor = FactoryBot.create(:user, :tutor)
    convenor = FactoryBot.create(:user, :convenor)
    admin = FactoryBot.create(:user, :admin)

    unit.employ_staff(tutor, Role.tutor)
    unit.employ_staff(convenor, Role.convenor)
    assert_nil unit.unit_role_for(admin)

    tracked_users = [
      convenor, tutor
    ]

    untracked_users = [
      student
    ]

    tracked_users.each do |user|
      SessionActivity.delete_all
      MarkingSession.delete_all
      add_auth_header_for(user: user)
      get "/api/projects/#{project.id}/task_def_id/#{td.id}/submission_details"
      assert_equal 200, last_response.status
      last_session = MarkingSession.last
      last_activity = SessionActivity.last

      assert_not last_session.nil?
      assert_not last_activity.nil?
      assert user, last_session.user
    end

    untracked_users.each do |user|
      SessionActivity.delete_all
      MarkingSession.delete_all
      add_auth_header_for(user: user)
      get "/api/projects/#{project.id}/task_def_id/#{td.id}/submission_details"
      assert_equal 200, last_response.status
      last_session = MarkingSession.last
      last_activity = SessionActivity.last

      assert last_session.nil?
      assert last_activity.nil?
    end

    users_can_get = [
      convenor, admin
    ]

    users_cant_get = [
      student, tutor
    ]

    Sidekiq.testing!(:inline) do
      users_can_get.each do |user|
        add_auth_header_for(user: user)

        get "/api/csv/units/#{unit.id}/tutor_times_summary"
        assert_equal 200, last_response.status, last_response_body
      end

      users_cant_get.each do |user|
        add_auth_header_for(user: user)

        get "/api/csv/units/#{unit.id}/tutor_times_summary"
        assert_equal 403, last_response.status, last_response_body
      end
    end

    Sidekiq.testing!(:inline) do
      [admin, tutor].each do |user|
        add_auth_header_for(user: user)

        get "/api/csv/units/#{unit.id}/my_marking_sessions"
        assert_equal 200, last_response.status, last_response_body
      end

      add_auth_header_for(user: student)
      get "/api/csv/units/#{unit.id}/my_marking_sessions"
      assert_equal 403, last_response.status, last_response_body
    end

    users_can_get = [
      convenor, tutor
    ]

    users_cant_get = [
      student
    ]

    Sidekiq.testing!(:inline) do
      users_can_get.each do |user|
        add_auth_header_for(user: user)

        get "/api/units/#{unit.id}/marking_sessions"
        assert_equal 200, last_response.status
      end

      users_cant_get.each do |user|
        add_auth_header_for(user: user)

        get "/api/units/#{unit.id}/marking_sessions"
        assert_equal 403, last_response.status
      end
    end
  end

  def test_marking_session_visibility_by_role
    other_tutor = FactoryBot.create(:user, :tutor)
    @unit.employ_staff(other_tutor, Role.tutor)
    other_session = FactoryBot.create(:marking_session,
                                      user: other_tutor,
                                      unit: @unit,
                                      ip_address: '127.0.0.1',
                                      start_time: 1.hour.ago,
                                      end_time: Time.zone.now)
    admin = FactoryBot.create(:user, :admin)
    assert_nil @unit.unit_role_for(admin)
    all_session_ids = [@marking_session.id, other_session.id].sort

    [@convenor, admin].each do |user|
      add_auth_header_for(user: user)
      get "/api/units/#{@unit.id}/marking_sessions"
      assert_equal 200, last_response.status
      session_ids = JSON.parse(last_response.body).map { |session| session['id'] }
      assert_equal all_session_ids, session_ids.sort
    end

    add_auth_header_for(user: @tutor)
    get "/api/units/#{@unit.id}/marking_sessions"
    assert_equal 200, last_response.status
    session_ids = JSON.parse(last_response.body).map { |session| session['id'] }
    assert_equal [@marking_session.id], session_ids

    @unit.employ_staff(admin, Role.tutor)
    assert_equal Role.tutor, @unit.unit_role_for(admin).role
    add_auth_header_for(user: admin)
    get "/api/units/#{@unit.id}/marking_sessions"
    assert_equal 200, last_response.status
    session_ids = JSON.parse(last_response.body).map { |session| session['id'] }
    assert_equal all_session_ids, session_ids.sort
  end

  def test_marking_sessions
    unit = FactoryBot.create(:unit, student_count: 2, task_count: 2)
    tutor = FactoryBot.create(:user, :tutor)
    unit.employ_staff(tutor, Role.tutor)

    project = unit.projects.first
    td = unit.task_definitions.first

    # Delete all sessions and activities
    SessionActivity.delete_all
    MarkingSession.delete_all

    # Load a submission from the inbox as a tutor

    add_auth_header_for(user: tutor)

    get "/api/projects/#{project.id}/task_def_id/#{td.id}/submission_details"
    assert_equal 200, last_response.status

    # Ensure new session has started and activity was created
    last_session = MarkingSession.last
    last_activity = SessionActivity.last

    assert_not last_session.nil?
    assert_not last_activity.nil?

    # > Force the session to be 10 minutes in the past
    travel 10.minutes
    travel 5.seconds # Ensure we're past the 10 minute mark

    # Create a comment as the tutor, ensure activity was created
    get "/api/projects/#{project.id}/task_def_id/#{td.id}/submission_details"
    assert_equal 200, last_response.status

    last_session = MarkingSession.last
    last_activity = SessionActivity.last

    assert_equal 10, last_session.duration_minutes

    # Ensure activity points to the same session
    assert_equal last_session, last_activity.marking_session

    # Ensure only one session exists still, ensure the duration has been updated to 10 minutes
    assert_equal 1, MarkingSession.count

    # Force the session to now be 30 minutes in the past
    travel 30.minutes # Go past the 15 minute threshold

    # Assess a task, ensure activity was created
    get "/api/projects/#{project.id}/task_def_id/#{td.id}/submission_details"
    assert_equal 200, last_response.status
    assert_equal 2, MarkingSession.count

    new_session = MarkingSession.last
    last_activity = SessionActivity.last

    # Ensure a new session was created
    assert_not_equal new_session, last_session

    # TODO: lazy
    assert_equal 3, SessionActivity.count

    assert_equal 10, last_session.duration_minutes
    assert_equal 0, new_session.duration_minutes
  end

  def test_assesment_activities
    unit = FactoryBot.create(:unit, student_count: 2, task_count: 2)
    tutor = FactoryBot.create(:user, :tutor)
    unit.employ_staff(tutor, Role.tutor)

    project = unit.projects.first
    td = unit.task_definitions.first

    SessionActivity.delete_all
    MarkingSession.delete_all

    add_auth_header_for(user: tutor)

    # Test add comment
    post "/api/projects/#{project.id}/task_def_id/#{td.id}/comments", { comment: "Test" }
    assert_equal 201, last_response.status
    last_activity = SessionActivity.last
    assert_equal project.id, last_activity.project.id
    assert_equal "add-comment", last_activity.action

    # Test get comments
    get "/api/projects/#{project.id}/task_def_id/#{td.id}/comments"
    assert_equal 200, last_response.status
    last_activity = SessionActivity.last
    assert_equal project.id, last_activity.project.id
    assert_equal "get-comments", last_activity.action

    # Test delete comment
    delete "/api/projects/#{project.id}/task_def_id/#{td.id}/comments/#{TaskComment.last.id}"
    assert_equal 204, last_response.status
    last_activity = SessionActivity.last
    assert_equal project.id, last_activity.project.id
    assert_equal "delete-comment", last_activity.action

    project.task_for_task_definition(td).add_text_comment(tutor, 'Manual tutor feedback')

    # Test asessment
    put "/api/projects/#{project.id}/task_def_id/#{td.id}", { trigger: 'complete' }
    assert_equal 200, last_response.status
    last_activity = SessionActivity.last
    assert_equal project.id, last_activity.project.id
    assert_equal "assessing", last_activity.action

    # Test get sunmission details
    get "/api/projects/#{project.id}/task_def_id/#{td.id}/submission_details"
    assert_equal 200, last_response.status
    last_activity = SessionActivity.last
    assert_equal project.id, last_activity.project.id
    assert_equal "get-submission-details", last_activity.action

    # Test get sunmission files
    get "/api/projects/#{project.id}/task_def_id/#{td.id}/submission_files"
    assert_equal 200, last_response.status
    last_activity = SessionActivity.last
    assert_equal project.id, last_activity.project.id
    assert_equal "get-submission-files", last_activity.action
  end

  def test_convenor_sees_distinct_assessed_project_ids_for_a_session
    second_project = FactoryBot.create(:project, unit: @unit)
    comment_only_project = FactoryBot.create(:project, unit: @unit)
    activities = @marking_session.session_activities
    2.times { activities.create!(action: 'assessing', project: @project) }
    activities.create!(action: 'assessing', project: second_project)
    activities.create!(action: 'add-comment', project: comment_only_project)

    add_auth_header_for(user: @convenor)
    get "/api/units/#{@unit.id}/marking_sessions"

    assert_equal 200, last_response.status
    session = JSON.parse(last_response.body).find { |row| row['id'] == @marking_session.id }
    assert_not_nil session
    assert_equal [@project.id, second_project.id].sort, session.fetch('assessed_project_ids').sort
  end

  def test_admin_can_view_workload_and_turnaround_with_or_without_a_tutor_role
    admin = FactoryBot.create(:user, :admin)
    RefreshTaskTurnaroundJob.new.perform(@unit.id)
    @marking_session.session_activities.create!(action: 'assessing', project: @project)
    add_auth_header_for(user: admin)

    [false, true].each do |assigned|
      @unit.employ_staff(admin, Role.tutor) if assigned
      get "/api/units/#{@unit.id}/marking_sessions"
      assert_equal 200, last_response.status
      session = last_response_body.find { |row| row['id'] == @marking_session.id }
      assert_equal [@project.id], session.fetch('assessed_project_ids')

      get "/api/units/#{@unit.id}/task_turnaround"
      assert_equal 200, last_response.status
      assert_equal @unit.id, last_response_body['unit_id']
    end
  end

  def test_global_observer_sees_assessed_projects_and_turnaround_unless_assigned_as_a_tutor
    observer = FactoryBot.create(:user, :tutor, observe_all_units: true)
    RefreshTaskTurnaroundJob.new.perform(@unit.id)
    @marking_session.session_activities.create!(action: 'assessing', project: @project)
    add_auth_header_for(user: observer)

    get "/api/units/#{@unit.id}/marking_sessions"
    assert_equal 200, last_response.status
    session = last_response_body.find { |row| row['id'] == @marking_session.id }
    assert_equal [@project.id], session.fetch('assessed_project_ids')

    get "/api/units/#{@unit.id}/task_turnaround"
    assert_equal 200, last_response.status
    assert_equal @unit.id, last_response_body['unit_id']

    @unit.employ_staff(observer, Role.tutor)
    own_session = FactoryBot.create(:marking_session, user: observer, unit: @unit)
    get "/api/units/#{@unit.id}/marking_sessions"
    assert_equal 200, last_response.status
    assert_equal [own_session.id], last_response_body.pluck('id')
    assert_not last_response_body.first.key?('assessed_project_ids')

    get "/api/units/#{@unit.id}/task_turnaround"
    assert_equal 403, last_response.status
  end

  def test_get_marking_sessions
    unit = FactoryBot.create(:unit, student_count: 2, task_count: 2)
    convenor = FactoryBot.create(:user, :convenor)
    unit.employ_staff(convenor, Role.convenor)

    add_auth_header_for(user: convenor)

    MarkingSession.delete_all

    sessions_per_day = [2, 4, 8, 16, 32, 64, 128] # 7 days
    today = Time.zone.today

    sessions_per_day.each_with_index do |count, i|
      date = today - i.days
      count.times do
        create(:marking_session,
               user: convenor,
               unit: unit,
               start_time: date.in_time_zone + rand(0..12).hours,
               end_time: date.in_time_zone + rand(13..23).hours,
               ip_address: '127.0.0.1')
      end
    end

    assert_equal sessions_per_day.sum, MarkingSession.count
    # Ensure that we're not retrieving sessions on days we're not requesting for
    [
      [0, 1], # today + yesterday, expect 2+4=6 sessions
      [2, 4], # 2 days ago to 4 days ago, expect 8+16+32=56 sessions
      [0, 6], # all 7 days, expect 2+4+8+16+32+64+128=254 sessions
      [4, 5]  # expect 32+64=96 sessions
    ].each do |range_start, range_end|
      start_date = (today - range_end).beginning_of_day
      end_date   = (today - range_start).end_of_day

      get "/api/units/#{unit.id}/marking_sessions?start_date=#{start_date}&end_date=#{end_date}"
      assert_equal 200, last_response.status

      body = JSON.parse(last_response.body)
      # sum the sessions in the range
      expected_count = sessions_per_day[range_start..range_end].sum
      assert_equal expected_count, body.size, "Expected #{expected_count} sessions from day #{range_end} to #{range_start}"
    end
  end

  def test_marking_sessions_tutorial_split
    unit = FactoryBot.create(:unit, student_count: 2, task_count: 2)
    unit_role = unit.staff.first
    convenor = unit_role.user

    activity_type = ActivityType.find_by(name: "Feedback")
    activity_type = ActivityType.create(name: "Feedback", abbreviation: "Feedback") if activity_type.nil?

    tutorial_stream = TutorialStream.create!({
                                               name: "feedback1",
                                               abbreviation: "feedback1",
                                               unit: unit,
                                               activity_type_id: activity_type.id,
                                               activity_type: activity_type
                                             })
    tutorial1 = Tutorial.create!({
                                   unit: unit,
                                   meeting_day: "Wednesday",
                                   meeting_time: "8:00",
                                   meeting_location: "-",
                                   code: "Tutorial1",
                                   unit_role: unit_role,
                                   abbreviation: "Tutorial1",
                                   tutorial_stream: tutorial_stream
                                 })

    tutorial2 = Tutorial.create!({
                                   unit: unit,
                                   meeting_day: "Wednesday",
                                   meeting_time: "11:00",
                                   meeting_location: "-",
                                   code: "Tutorial2",
                                   unit_role: unit_role,
                                   abbreviation: "Tutorial2",
                                   tutorial_stream: tutorial_stream
                                 })

    tutorial3 = Tutorial.create!({
                                   unit: unit,
                                   meeting_day: "Wednesday",
                                   meeting_time: "13:00",
                                   meeting_location: "-",
                                   code: "Tutorial3",
                                   unit_role: unit_role,
                                   abbreviation: "Tutorial3",
                                   tutorial_stream: tutorial_stream
                                 })

    tutorial4 = Tutorial.create!({
                                   unit: unit,
                                   meeting_day: "Thursday",
                                   meeting_time: "12:00",
                                   meeting_location: "-",
                                   code: "Tutorial4",
                                   unit_role: unit_role,
                                   abbreviation: "Tutorial4",
                                   tutorial_stream: tutorial_stream
                                 })

    MarkingSession.delete_all

    # Find the most recent Wednesday
    today = Time.zone.today
    wednesday_offset = (today.wday - 3) % 7
    wednesday = today - wednesday_offset.days

    # start_time = wednesday.to_time.change(hour: 10, min: 0) # 10:00am
    start_time = wednesday.in_time_zone.change(hour: 5, min: 4) # 11:05am
    end_time   = wednesday.in_time_zone.change(hour: 18, min: 0) # 3:00pm

    current_time = start_time

    # unit = Unit.first
    project = unit.projects.first
    task = project.task_for_task_definition(unit.task_definitions.first)

    while current_time <= end_time
      travel_to current_time do
        SessionTracker.record_assessment_activity(
          action: 'get-submission-details',
          user: convenor,
          project: project,
          ip_address: '127.0.0.1',
          task: task
        )
      end

      current_time += 5.minutes
    end

    expected_marking_sessions_during_tutorial = 3
    expected_marking_sessions_outside_tutorial = 3
    expected_marking_sessions = expected_marking_sessions_during_tutorial + expected_marking_sessions_outside_tutorial

    assert_equal expected_marking_sessions, MarkingSession.count
    assert_equal expected_marking_sessions_during_tutorial, MarkingSession.where(during_tutorial: true).count
    assert_equal expected_marking_sessions_outside_tutorial, MarkingSession.where(during_tutorial: false).count

    thursday = wednesday + 1.day

    start_time = thursday.in_time_zone.change(hour: 12, min: 4) # 12:05pm
    end_time   = thursday.in_time_zone.change(hour: 15, min: 0) # 3:00pm

    current_time = start_time

    while current_time <= end_time
      travel_to current_time do
        SessionTracker.record_assessment_activity(
          action: 'get-submission-details',
          user: convenor,
          project: project,
          ip_address: '127.0.0.1',
          task: task
        )
      end

      current_time += 5.minutes
    end

    start_time = thursday.in_time_zone.change(hour: 17, min: 0) # 5:00pm
    end_time   = thursday.in_time_zone.change(hour: 18, min: 0) # 6:00pm

    current_time = start_time

    while current_time <= end_time
      travel_to current_time do
        SessionTracker.record_assessment_activity(
          action: 'get-submission-details',
          user: convenor,
          project: project,
          ip_address: '127.0.0.1',
          task: task
        )
      end

      current_time += 5.minutes
    end

    expected_marking_sessions_during_tutorial = 4
    expected_marking_sessions_outside_tutorial = 5
    expected_marking_sessions = expected_marking_sessions_during_tutorial + expected_marking_sessions_outside_tutorial

    assert_equal expected_marking_sessions, MarkingSession.count
    assert_equal expected_marking_sessions_during_tutorial, MarkingSession.where(during_tutorial: true).count
    assert_equal expected_marking_sessions_outside_tutorial, MarkingSession.where(during_tutorial: false).count
  end

  def test_marking_session_csv_data
    unit = FactoryBot.create(:unit, student_count: 2, task_count: 2)
    MarkingSession.delete_all

    user = unit.staff.first.user
    start_time = Time.zone.now - 2.hours

    session_start = start_time + 1.hour
    session_end   = session_start + 30.minutes

    session_count = 15

    session_count.times do |i|
      # 5 sessions during tutorial
      # 10 sessions outside of tutorial
      during_tutorial = i < 5

      MarkingSession.create!(
        user: user,
        unit: unit,
        ip_address: Faker::Internet.ip_v4_address,
        start_time: session_start,
        end_time: session_end,
        during_tutorial: during_tutorial
      )
    end

    summary_without_tutorials = unit.get_tutor_times(start_date: Time.zone.now - 1.week, end_date: Time.zone.now + 1.week, timezone: Time.zone, ignore_sessions_during_tutorials: true)
    summary_with_tutorials = unit.get_tutor_times(start_date: Time.zone.now - 1.week, end_date: Time.zone.now + 1.week, timezone: Time.zone, ignore_sessions_during_tutorials: false)

    # 10 sessions, 30 minutes each
    assert_equal 300, summary_without_tutorials.first[:total_minutes]

    # 15 total sessions, 30 minutes each
    assert_equal 450, summary_with_tutorials.first[:total_minutes]

    unit_role = unit.unit_role_for(user)

    sessions_data = unit_role.get_marking_sessions(start_date: Time.zone.now - 1.week, end_date: Time.zone.now + 1.week)
    assert_equal session_count, sessions_data.count
    assert_equal 30, sessions_data.first[:duration_minutes]
  end

end
