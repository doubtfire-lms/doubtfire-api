# frozen_string_literal: true

require 'test_helper'

class ModerationQueueTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper
  include ActiveSupport::Testing::TimeHelpers

  def app
    Rails.application
  end

  def setup
    super
    @unit = FactoryBot.create(:unit, with_students: false, stream_count: 1, task_count: 1)
    @definition = @unit.task_definitions.first
    @mentor = @unit.employ_staff(FactoryBot.create(:user, :tutor), Role.tutor)
    @marker = @unit.employ_staff(FactoryBot.create(:user, :tutor), Role.tutor)
    @marker.update!(mentor: @mentor)
    @tutorial = FactoryBot.create(:tutorial, unit: @unit, tutorial_stream: @definition.tutorial_stream, unit_role: @marker)
    @path = "/api/units/#{@unit.id}/tasks/moderation"
    add_auth_header_for(user: @unit.main_convenor_user)
  end

  def test_count_and_rows_agree_as_feedback_ages_and_tasks_are_moderated
    older = moderated_task(feedback: 2.hours.ago)
    newer = moderated_task(feedback: 1.hour.ago, state: :waiting_for_new_feedback)
    recent = moderated_task(feedback: 10.minutes.ago)
    moderated_task(feedback: nil)
    moderated_task(feedback: 4.hours.ago, state: :resolved)
    moderated_task(feedback: 3.hours.ago, last_moderated: 2.hours.ago)
    assert_queue(older, newer)

    # New escalations, dismissals and snoozes must not wait for the next refresh.
    escalation = moderated_task(feedback: nil, type: :escalation)
    assert_queue(escalation, older, newer)
    older.moderated_task.update!(state: :resolved)
    newer.moderated_task.update!(state: :waiting_for_new_feedback, last_moderated_date: Time.current)
    assert_queue(escalation)
    travel(6.minutes) { assert_queue(escalation, recent) }
  end

  def test_cached_candidates_respect_current_mentor_and_enrolment
    task = moderated_task
    other = FactoryBot.create(:tutorial, unit: @unit, tutorial_stream: @definition.tutorial_stream, unit_role: @unit.main_convenor)
    escalation = moderated_task(tutorial: other, type: :escalation)
    # Teaching this student in another stream does not give the mentor access to the escalation.
    other_stream = FactoryBot.create(:tutorial_stream, unit: @unit)
    escalation.project.enrol_in(FactoryBot.create(:tutorial, unit: @unit, campus: other.campus, tutorial_stream: other_stream, unit_role: @marker))
    assert_queue(escalation, task)

    add_auth_header_for(user: @mentor.user)
    assert_queue(task)
    @marker.update!(mentor: nil)
    assert_queue

    add_auth_header_for(user: FactoryBot.create(:user, :admin))
    assert_queue(escalation, task)
    task.project.update!(enrolled: false)
    assert_queue(escalation)
  end

  def test_hourly_job_refreshes_previously_empty_candidates
    task = moderated_task(feedback: nil)
    assert_queue
    travel_to(30.minutes.ago) { task.add_text_comment(@marker.user, 'Review the last step.') }
    RefreshModerationFeedbackTimestampsJob.new.perform
    assert_queue(task)
  end

  def test_students_cannot_read_the_count_or_queue
    add_auth_header_for(user: moderated_task.project.user)
    get @path, count_only: true
    assert_equal 403, last_response.status
    get @path
    assert_equal 403, last_response.status
  end

  private

  def moderated_task(tutorial: @tutorial, feedback: 1.hour.ago, type: :random_sample, state: :open, last_moderated: nil)
    project = FactoryBot.create(:project, unit: @unit, campus: tutorial.campus)
    project.enrol_in(tutorial)
    task = FactoryBot.create(:task, project: project, task_definition: @definition, last_tutor_feedback_at: feedback)
    ModeratedTask.create!(task: task, task_definition: @definition, moderation_type: type,
                          state: state, last_moderated_date: last_moderated)
    task
  end

  def assert_queue(*tasks)
    get @path, count_only: true
    assert_equal 200, last_response.status
    assert_equal({ 'count' => tasks.size }, last_response_body)
    get @path
    assert_equal 200, last_response.status
    assert_equal tasks.map(&:id), last_response_body.pluck('id')
    assert_equal tasks.map { |task| task.moderated_task.moderation_type }, last_response_body.pluck('moderation_type')
  end
end
