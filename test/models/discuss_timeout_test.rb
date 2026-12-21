require 'test_helper'

class DiscussTimeoutTest < ActiveSupport::TestCase
  def test_discussion_timeout_stops_after_last_teaching_date
    travel_to Time.zone.parse('2026-09-21 08:00:00') do
      unit = FactoryBot.create(
        :unit,
        start_date: Time.zone.parse('2026-06-01 00:00:00'),
        end_date: Time.zone.parse('2026-09-30 00:00:00'),
        last_teaching_date: Date.new(2026, 9, 20),
        discuss_timeout_enabled: true,
        send_notifications: false
      )
      task = unit.active_projects.first.task_for_task_definition(unit.task_definitions.first)
      task.update!(task_status: TaskStatus.discuss, moved_to_discuss_at: Time.zone.parse('2026-09-01 12:00:00'))

      assert unit.within_teaching_dates?
      assert_not unit.within_last_teaching_date?
      assert_not_includes Unit.within_last_teaching_date, unit
      assert_equal 0, unit.notify_discuss_timeouts!
      assert_equal TaskStatus.discuss, task.reload.task_status
    end
  end

  def test_custom_unit_defaults_last_teaching_date_to_end_date
    unit = FactoryBot.create(:unit, with_students: false)

    assert_equal unit.end_date.to_date, unit.last_teaching_date
  end

  def test_deadlines_on_or_after_last_teaching_date_do_not_warn_or_expire
    travel_to Time.zone.parse('2026-09-19 08:00:00') do
      unit = FactoryBot.create(
        :unit,
        start_date: Time.zone.parse('2026-06-01 00:00:00'),
        end_date: Time.zone.parse('2026-09-30 00:00:00'),
        last_teaching_date: Date.new(2026, 9, 20),
        discuss_timeout_enabled: true,
        send_notifications: false
      )
      project = unit.active_projects.first
      tasks = unit.task_definitions.first(2).map { |definition| project.task_for_task_definition(definition) }

      tasks.zip([6, 7]).each do |task, day|
        task.update!(task_status: TaskStatus.discuss)
        task.update!(moved_to_discuss_at: Time.zone.local(2026, 9, day, 8, 0, 0))
      end

      assert_equal [Date.new(2026, 9, 20), Date.new(2026, 9, 21)], tasks.map(&:discuss_timeout_expiry_date)
      assert_equal 0, unit.notify_discuss_timeouts!
      assert(tasks.all? { |task| task.reload.notified_discuss_warning_at.nil? })
      assert(tasks.all? { |task| task.comments.where(content_type: DiscussTimeoutComment.warning).none? })

      travel_to Time.zone.parse('2026-09-20 08:00:00')
      assert_equal 0, unit.notify_discuss_timeouts!

      travel_to Time.zone.parse('2026-09-22 08:00:00')
      assert_equal 0, unit.notify_discuss_timeout_for(tasks.first)
      assert(tasks.all? { |task| task.reload.task_status == TaskStatus.discuss })
      assert(tasks.all? { |task| task.notified_discuss_expiry_at.nil? })
    end
  end

  def test_discussion_deadline_uses_breaks_for_the_students_campus
    teaching_period = FactoryBot.create(
      :teaching_period,
      start_date: Time.zone.parse('2026-06-01 00:00:00'),
      end_date: Time.zone.parse('2026-09-30 23:59:59'),
      active_until: Time.zone.parse('2026-10-31 23:59:59')
    )
    campus = FactoryBot.create(:campus)
    other_campus = FactoryBot.create(:campus)
    teaching_period.add_break(Time.zone.parse('2026-07-13 00:00:00'), 7, [other_campus.id])
    teaching_period.add_break(Time.zone.parse('2026-07-27 00:00:00'), 7, [campus.id])
    unit = FactoryBot.create(:unit, teaching_period: teaching_period)
    task = unit.active_projects.first.task_for_task_definition(unit.task_definitions.first)
    task.project.update!(campus: campus)
    task.update!(moved_to_discuss_at: Time.zone.parse('2026-07-06 12:00:00'))

    assert_equal Time.zone.parse('2026-07-20 23:59:59.999999999'), task.discuss_timeout_expiry_at(14)
  end

  def test_teaching_period_break_pauses_warning_and_expiry
    travel_to Time.zone.parse('2026-07-23 12:00:00') do
      teaching_period = FactoryBot.create(
        :teaching_period,
        start_date: Time.zone.parse('2026-06-01 00:00:00'),
        end_date: Time.zone.parse('2026-09-30 23:59:59'),
        active_until: Time.zone.parse('2026-10-31 23:59:59')
      )
      teaching_period.add_break(Time.zone.parse('2026-07-13 00:00:00'), 7)
      unit = FactoryBot.create(
        :unit,
        teaching_period: teaching_period,
        discuss_timeout_enabled: true,
        discuss_timeout_warning_days: 7,
        discuss_timeout_expire_days: 14,
        send_notifications: false
      )
      task = unit.active_projects.first.task_for_task_definition(unit.task_definitions.first)
      task.update!(task_status: TaskStatus.discuss)
      task.update!(moved_to_discuss_at: Time.zone.parse('2026-07-06 12:00:00'))

      assert_equal 10, task.discuss_timeout_elapsed_days
      assert_equal Time.zone.parse('2026-07-27 23:59:59.999999999'), task.discuss_timeout_expiry_at
      assert_equal 1, unit.notify_discuss_timeouts!
      assert_equal TaskStatus.discuss, task.reload.task_status
      assert task.notified_discuss_warning_at.present?

      travel 4.days

      assert_equal 14, task.discuss_timeout_elapsed_days
      assert_equal 0, unit.notify_discuss_timeouts!
      assert_equal TaskStatus.discuss, task.reload.task_status

      travel 1.day

      assert_equal 1, unit.notify_discuss_timeouts!
      assert_equal TaskStatus.fix_and_resubmit, task.reload.task_status
    end
  end

  def test_discussion_remains_open_through_the_entire_expiry_date
    travel_to Time.zone.parse('2026-10-22 08:00:00') do
      unit = FactoryBot.create(
        :unit,
        discuss_timeout_enabled: true,
        discuss_timeout_warning_days: 7,
        discuss_timeout_expire_days: 14,
        send_notifications: false
      )
      project = unit.active_projects.first
      tasks = unit.task_definitions.first(2).map { |definition| project.task_for_task_definition(definition) }
      tasks.zip(['07:00:00', '09:00:00']).each do |task, time|
        task.update!(task_status: TaskStatus.discuss)
        task.update!(moved_to_discuss_at: Time.zone.parse("2026-10-08 #{time}"))
        assert_equal Time.zone.parse('2026-10-22 23:59:59.999999999'), task.discuss_timeout_expiry_at
        assert_equal Date.new(2026, 10, 22), task.discuss_timeout_expiry_date
      end

      assert_equal 2, unit.notify_discuss_timeouts!
      assert(tasks.all? { |task| task.reload.task_status == TaskStatus.discuss })

      travel_to Time.zone.parse('2026-10-22 23:59:59')
      assert_equal 0, unit.notify_discuss_timeouts!
      assert(tasks.all? { |task| task.reload.task_status == TaskStatus.discuss })

      travel_to Time.zone.parse('2026-10-23 08:00:00')
      assert_equal 2, unit.notify_discuss_timeouts!
      assert(tasks.all? { |task| task.reload.task_status == TaskStatus.fix_and_resubmit })
    end
  end

  def test_no_notifications_once_the_teaching_period_has_ended
    teaching_period = FactoryBot.create(
      :teaching_period,
      start_date: Time.zone.parse('2026-06-01 00:00:00'),
      end_date: Time.zone.parse('2026-09-30 23:59:59'),
      active_until: Time.zone.parse('2026-10-31 23:59:59')
    )
    unit = FactoryBot.create(
      :unit,
      teaching_period: teaching_period,
      discuss_timeout_enabled: true,
      discuss_timeout_warning_days: 7,
      discuss_timeout_expire_days: 14,
      send_notifications: false
    )
    task = unit.active_projects.first.task_for_task_definition(unit.task_definitions.first)
    task.update!(task_status: TaskStatus.discuss)
    task.update!(moved_to_discuss_at: Time.zone.parse('2026-09-20 12:00:00'))

    # Past end_date but before active_until
    travel_to Time.zone.parse('2026-10-05 12:00:00') do
      assert_not unit.within_teaching_dates?
      assert_equal 0, unit.notify_discuss_timeouts!
      assert_equal TaskStatus.discuss, task.reload.task_status
      assert_nil task.notified_discuss_warning_at
      assert_nil task.notified_discuss_expiry_at
    end
  end

  def test_notifications_still_run_on_the_end_date
    teaching_period = FactoryBot.create(
      :teaching_period,
      start_date: Time.zone.parse('2026-06-01 00:00:00'),
      end_date: Time.zone.parse('2026-09-30 23:59:59'),
      active_until: Time.zone.parse('2026-10-31 23:59:59')
    )
    unit = FactoryBot.create(
      :unit,
      teaching_period: teaching_period,
      discuss_timeout_enabled: true,
      discuss_timeout_warning_days: 7,
      discuss_timeout_expire_days: 14,
      send_notifications: false
    )
    task = unit.active_projects.first.task_for_task_definition(unit.task_definitions.first)
    task.update!(task_status: TaskStatus.discuss)
    task.update!(moved_to_discuss_at: Time.zone.parse('2026-09-15 12:00:00'))

    travel_to Time.zone.parse('2026-09-30 12:00:00') do
      assert unit.within_teaching_dates?
      assert_equal 1, unit.notify_discuss_timeouts!
      assert_equal TaskStatus.fix_and_resubmit, task.reload.task_status
    end
  end

  def test_no_notifications_once_a_unit_without_a_teaching_period_has_ended
    unit = FactoryBot.create(
      :unit,
      discuss_timeout_enabled: true,
      discuss_timeout_warning_days: 7,
      discuss_timeout_expire_days: 14,
      send_notifications: false
    )
    task = unit.active_projects.first.task_for_task_definition(unit.task_definitions.first)
    task.update!(task_status: TaskStatus.discuss)
    task.update!(moved_to_discuss_at: 15.days.ago)

    travel_to unit.end_date + 1.day do
      assert_not unit.within_teaching_dates?
      assert_equal 0, unit.notify_discuss_timeouts!
      assert_equal TaskStatus.discuss, task.reload.task_status
    end
  end

  def test_expiry_forces_fix_and_resubmit_without_feedback_and_adds_comments_in_order
    unit = FactoryBot.create(
      :unit,
      discuss_timeout_enabled: true,
      discuss_timeout_warning_days: 7,
      discuss_timeout_expire_days: 14,
      send_notifications: false
    )
    project = unit.active_projects.first
    task = project.task_for_task_definition(unit.task_definitions.first)
    task.update!(task_status: TaskStatus.discuss)
    task.update!(
      moved_to_discuss_at: 15.days.ago,
      notified_discuss_warning_at: nil,
      notified_discuss_expiry_at: nil
    )

    assert_equal 1, unit.notify_discuss_timeouts!

    task.reload
    assert_equal TaskStatus.fix_and_resubmit, task.task_status

    expiry_comment, status_comment = task.comments.order(:created_at, :id).last(2)
    assert_equal 'status', status_comment.content_type
    assert_equal TaskStatus.fix_and_resubmit, status_comment.task_status
    assert_equal DiscussTimeoutComment.expired, expiry_comment.content_type
    assert_includes expiry_comment.comment, 'because it was not discussed by the deadline'
    assert_equal [User.system, User.system], [status_comment.user, expiry_comment.user]
    assert_equal %w[discuss_expired discuss_expired], [status_comment.source, expiry_comment.source]
    assert_equal User.system, task.task_submissions.last.assessor
    assert_equal ['discuss_expired'], Notification.where(task: task, recipient: project.student).unread.pluck(:kind)
  end
end
