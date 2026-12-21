require 'test_helper'

class TutorialRemindersApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  setup do
    @start = Time.zone.local(2026, 12, 7, 10)
    travel_to @start
    period = FactoryBot.create(:teaching_period, start_date: Date.current - 1.week)
    @unit = FactoryBot.create(:unit, teaching_period: period, with_students: false, task_count: 0,
                                     tutorials: 0, staff_count: 0, campus_count: 0, outcome_count: 0)
    @tutor = FactoryBot.create(:user, :tutor)
    @role = @unit.employ_staff(@tutor, Role.tutor)
    @tutorial = FactoryBot.create(:tutorial, unit: @unit, unit_role: @role, campus: nil,
                                             meeting_day: 'Monday', meeting_time: '10:00', duration_minutes: 60)
    @project = FactoryBot.create(:project, unit: @unit)
    @project.tutorial_enrolments.create!(tutorial: @tutorial)
  end

  def test_reminder_boundaries_and_read_keys_do_not_create_notifications
    assert_no_difference 'Notification.count' do
      travel_to @start - 15.minutes - 1.second
      before_start = reminders_for(@tutor)
      assert_empty before_start.fetch('reminders')
      assert_equal 1000, before_start.fetch('refreshAfterMs')

      travel_to @start - 15.minutes
      early = reminders_for(@tutor)
      reminder = early.fetch('reminders').sole
      assert_equal 'Your tutorial is starting soon', reminder.fetch('message')
      assert_equal 'tutorial_session', reminder.dig('destination', 'type')
      assert_equal 1, early.fetch('unreadCount')

      travel_to @start
      current = reminders_for(@tutor, read_keys: [reminder.fetch('key')])
      assert_equal 'Your tutorial is in progress', current.fetch('reminders').sole.fetch('message')
      assert_equal 0, current.fetch('unreadCount')

      travel_to @start + 1.hour
      assert_empty reminders_for(@tutor).fetch('reminders')
    end
  end

  def test_read_keys_only_apply_to_one_occurrence
    key = reminders_for(@tutor).fetch('reminders').sole.fetch('key')

    travel_to @start + 1.week
    assert_equal 1, reminders_for(@tutor, read_keys: [key]).fetch('unreadCount')
  end

  def test_enrolment_and_preview_are_project_scoped
    student = reminders_for(@project.user)
    reminder = student.fetch('reminders').sole
    assert_equal @project.id, reminder.dig('tutorial', 'projectId')
    assert_equal "/projects/#{@project.id}/tutorials", reminder.dig('destination', 'path')
    assert_equal 1, student.fetch('unreadCount')

    preview = reminders_for(@tutor, project_id: @project.id)
    assert_equal student.fetch('reminders'), preview.fetch('reminders')
    assert_equal 0, preview.fetch('unreadCount')

    @project.tutorial_enrolments.destroy_all
    assert_empty reminders_for(@project.user).fetch('reminders')
  end

  def test_other_students_cannot_preview_a_project
    other = FactoryBot.create(:project, unit: @unit)
    add_auth_header_for(user: other.user)
    post_json '/api/notifications/tutorial_reminders', { project_id: @project.id }
    assert_equal 403, last_response.status
  end

  def test_observers_and_unallocated_staff_do_not_get_tutor_reminders
    assert_empty reminders_for(@unit.main_convenor_user).fetch('reminders')
    @role.update!(observer_only: true)
    assert_empty reminders_for(@tutor).fetch('reminders')
  end

  private

  def reminders_for(user, params = {})
    add_auth_header_for(user: user)
    post_json '/api/notifications/tutorial_reminders', params
    assert_equal 200, last_response.status, last_response.body
    last_response_body
  end
end
