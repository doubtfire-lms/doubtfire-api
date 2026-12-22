require 'test_helper'

class NotificationsApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  def setup
    super
    @unit = FactoryBot.create(:unit, :single_student, task_count: 1)
    @project = @unit.active_projects.first
    @task = @project.task_for_task_definition(@unit.task_definitions.first)
    @student = @project.student
    @tutor = @project.tutor_for(@task.task_definition)
    @task.add_text_comment(@tutor, 'New feedback')
    add_auth_header_for(user: @student)
  end

  def test_get_returns_only_current_users_grouped_notifications
    other_user = FactoryBot.create(:user)
    FactoryBot.create(:notification, recipient: other_user, unit: @unit)

    get '/api/notifications'

    assert_equal 200, last_response.status
    assert_equal 1, last_response_body['groups'].count
    assert_equal @task.id, last_response_body.dig('groups', 0, 'task', 'id')
    assert_equal 1, last_response_body['unread_count']
    assert_equal({ @unit.id.to_s => 1 }, last_response_body['unread_counts_by_unit'])
  end

  def test_unread_count_counts_a_task_group_instead_of_each_event
    @task.add_text_comment(@tutor, 'More feedback')
    @task.add_status_comment(@tutor, TaskStatus.fix_and_resubmit)

    get '/api/notifications/unread_count'

    assert_equal 200, last_response.status
    assert_equal 1, last_response_body['count']
    assert_equal({ @unit.id.to_s => 1 }, last_response_body['unread_counts_by_unit'])
  end

  def test_unread_count_returns_grouped_counts_for_each_unit
    other_unit = FactoryBot.create(:unit, with_students: false, task_count: 0)
    FactoryBot.create(:notification, recipient: @student, unit: other_unit)

    get '/api/notifications/unread_count'

    assert_equal 200, last_response.status
    assert_equal 2, last_response_body['count']
    assert_equal({ @unit.id.to_s => 1, other_unit.id.to_s => 1 }, last_response_body['unread_counts_by_unit'])
  end

  def test_feedback_warnings_group_by_unit_and_email_delivery_batch
    @student.received_notifications.destroy_all
    delivered_at = Time.current.change(usec: 0)
    2.times do
      FactoryBot.create(
        :notification,
        recipient: @student,
        unit: @unit,
        kind: 'feedback_warning',
        email_processed_at: delivered_at,
        email_sent_at: delivered_at
      )
    end
    FactoryBot.create(
      :notification,
      recipient: @student,
      unit: @unit,
      kind: 'feedback_warning'
    )

    get '/api/notifications', state: 'unread'

    assert_equal 2, last_response_body['unread_count']
    assert_equal [1, 2], last_response_body['groups'].map { |group| group.dig('counts', 'feedback_warning') }.sort
    assert_equal [{ 'type' => 'unit_inbox', 'unit_id' => @unit.id }],
                 last_response_body['groups'].pluck('destination').uniq
  end

  def test_portfolio_notifications_are_grouped_by_project
    @student.received_notifications.destroy_all
    Notification.create_for_portfolio(@project, success: true)

    get '/api/notifications'

    assert_equal 200, last_response.status
    assert_equal 1, last_response_body['unread_count']
    assert_equal @project.id, last_response_body.dig('groups', 0, 'project_id')
    assert_equal({ 'portfolio_ready' => 1 }, last_response_body.dig('groups', 0, 'counts'))
  end

  def test_communication_emails_are_returned_individually_with_their_full_content
    @student.received_notifications.destroy_all
    2.times do |index|
      Notification.create_for_communication_email(
        recipient: @student,
        unit: @unit,
        project: @project,
        actor: @tutor,
        subject: "Update #{index}",
        body: "Full email body #{index}",
        deduplication_key: "communication-email:api-test:#{index}"
      )
    end

    get '/api/notifications', state: 'unread'

    assert_equal 200, last_response.status
    assert_equal 2, last_response_body['unread_count']
    assert_equal 2, last_response_body['groups'].count
    assert_equal ['Update 0', 'Update 1'], last_response_body['groups'].pluck('message_subject').sort
    assert_equal ['Full email body 0', 'Full email body 1'], last_response_body['groups'].pluck('message_body').sort
  end

  def test_get_pages_groups_and_keeps_unread_counts
    @student.received_notifications.destroy_all
    2.times do |index|
      Notification.create_for_communication_email(
        recipient: @student,
        unit: @unit,
        project: @project,
        actor: @tutor,
        subject: "Page #{index}",
        body: "Message #{index}",
        deduplication_key: "communication-email:page-test:#{index}"
      )
    end

    get '/api/notifications', state: 'unread', page: 2, per_page: 1

    assert_equal 200, last_response.status
    assert_equal 2, last_response_body['total']
    assert_equal 2, last_response_body['page']
    assert_equal 1, last_response_body['per_page']
    assert_equal 1, last_response_body['groups'].length
    assert_equal 2, last_response_body['unread_count']
    assert_equal({ @unit.id.to_s => 2 }, last_response_body['unread_counts_by_unit'])
  end

  def test_weekly_summaries_are_returned_individually_with_structured_statistics
    @student.received_notifications.destroy_all
    settings = NotificationSetting.for(@student)
    settings.update!(channels: settings.channels.merge('weekly_summary' => %w[in_app email]))
    data = {
      audience: 'student',
      week_start: 1.week.ago.iso8601,
      week_end: Time.current.iso8601,
      unit_comments: 8,
      unit_task_activity: 12,
      sent_comments: 2,
      received_comments: 3,
      task_activity: 4,
      student_task_activity: 4,
      tutor_allocated: true,
      top_tasks: []
    }
    Notification.create_weekly_summary(recipient: @student, unit: @unit, project: @project, data: data)

    get '/api/notifications', state: 'unread'

    assert_equal 200, last_response.status
    assert_equal 1, last_response_body['unread_count']
    assert_equal({ 'weekly_summary' => 1 }, last_response_body.dig('groups', 0, 'counts'))
    assert_equal 3, last_response_body.dig('groups', 0, 'weekly_summary', 'received_comments')
    assert_nil last_response_body.dig('groups', 0, 'message_body')
  end

  def test_staff_weekly_summary_returns_only_the_selected_staff_summary
    role = FactoryBot.create(:unit_role, unit: @unit, role: Role.tutor)
    summary = { 'audience' => 'staff', 'assessed_tasks' => 3 }
    notification = FactoryBot.create(
      :notification, recipient: role.user, unit: @unit, kind: 'weekly_summary', message_body: summary.to_json
    )
    FactoryBot.create(
      :notification, recipient: role.user, unit: @unit, project: @project, kind: 'weekly_summary',
                     message_body: { audience: 'student' }.to_json
    )
    FactoryBot.create(
      :notification, recipient: @unit.convenors.first.user, unit: @unit, kind: 'weekly_summary',
                     message_body: { audience: 'staff', assessed_tasks: 10 }.to_json
    )
    observer = FactoryBot.create(:user, :convenor, observe_all_units: true)
    [@unit.convenors.first.user, FactoryBot.create(:user, :admin), observer].each do |viewer|
      add_auth_header_for(user: viewer)
      get "/api/units/#{@unit.id}/staff/#{role.id}/weekly_summary"
      assert_equal 200, last_response.status
      assert_equal({ 'weekly_summary' => summary }, last_response_body)
      assert_nil notification.reload.read_at
    end

    @unit.employ_staff(observer, Role.tutor)
    get "/api/units/#{@unit.id}/staff/#{role.id}/weekly_summary"
    assert_equal 403, last_response.status
  end

  def test_tutor_can_view_their_latest_weekly_summary_even_when_read_and_email_only
    tutor = FactoryBot.create(:user, :tutor)
    role = @unit.employ_staff(tutor, Role.tutor)
    settings = NotificationSetting.for(tutor)
    settings.update!(channels: settings.channels.merge('weekly_summary' => ['email']))
    summary = { 'audience' => 'staff', 'assessed_tasks' => 4 }
    FactoryBot.create(
      :notification, recipient: tutor, unit: @unit, kind: 'weekly_summary', created_at: 6.weeks.ago,
                     read_at: 5.weeks.ago, message_body: summary.to_json
    )
    FactoryBot.create(
      :notification, recipient: tutor, unit: @unit, kind: 'weekly_summary', created_at: 7.weeks.ago,
                     message_body: { audience: 'staff', assessed_tasks: 2 }.to_json
    )
    add_auth_header_for(user: tutor)

    get "/api/units/#{@unit.id}/staff/#{role.id}/weekly_summary"

    assert_equal 200, last_response.status
    assert_equal({ 'weekly_summary' => summary }, last_response_body)
  end

  def test_staff_weekly_summary_denies_tutor_access_to_another_staff_member_in_the_same_unit
    tutor = FactoryBot.create(:user, :tutor)
    FactoryBot.create(:unit_role, unit: @unit, user: tutor, role: Role.tutor)
    other_staff = @unit.convenors.first
    add_auth_header_for(user: tutor)

    get "/api/units/#{@unit.id}/staff/#{other_staff.id}/weekly_summary"

    assert_equal 403, last_response.status
  end

  def test_staff_weekly_summary_requires_dashboard_access_in_the_requested_unit
    role = @unit.staff.first
    get "/api/units/#{@unit.id}/staff/#{role.id}/weekly_summary"
    assert_equal 403, last_response.status

    other_unit = FactoryBot.create(:unit, with_students: false, task_count: 0)
    add_auth_header_for(user: other_unit.convenors.first.user)
    get "/api/units/#{@unit.id}/staff/#{role.id}/weekly_summary"
    assert_equal 403, last_response.status

    get "/api/units/#{other_unit.id}/staff/#{role.id}/weekly_summary"
    assert_equal 404, last_response.status
  end

  def test_get_filters_groups_by_category_and_search
    get '/api/notifications',
        state: 'unread',
        kinds: ['new_task_comment'],
        query: @unit.code

    assert_equal 200, last_response.status
    assert_equal 1, last_response_body['groups'].count
    assert_equal({ 'new_task_comment' => 1 }, last_response_body.dig('groups', 0, 'counts'))
  end

  def test_mark_read_cannot_update_another_users_notification
    own_notification = Notification.find_by!(recipient: @student)
    other_notification = FactoryBot.create(:notification, unit: @unit)

    put_json '/api/notifications/read',
             notification_ids: [own_notification.id, other_notification.id]

    assert_equal 200, last_response.status
    assert_not_nil own_notification.reload.read_at
    assert_nil other_notification.reload.read_at
  end

  def test_mark_read_cannot_clear_a_tutor_note_notification
    notification, = create_tutor_note_notification(recipient: @student)

    put_json '/api/notifications/read', notification_ids: [notification.id]

    assert_equal 200, last_response.status
    assert_equal 0, last_response_body['count']
    assert_nil notification.reload.read_at
  end

  def test_mark_all_read_can_be_scoped_to_a_unit
    own_notification = Notification.find_by!(recipient: @student)
    other_unit = FactoryBot.create(:unit, with_students: false, task_count: 0)
    other_notification = FactoryBot.create(:notification, recipient: @student, unit: other_unit)

    put_json '/api/notifications/read_all', unit_id: @unit.id

    assert_equal 200, last_response.status
    assert_not_nil own_notification.reload.read_at
    assert_nil other_notification.reload.read_at
  end

  def test_mark_all_read_leaves_tutor_note_notifications_unread
    notification, = create_tutor_note_notification(recipient: @student)

    put_json '/api/notifications/read_all', {}

    assert_equal 200, last_response.status
    assert_nil notification.reload.read_at
  end

  def test_marking_a_tutor_note_read_clears_its_recipient_notification
    recipient = FactoryBot.create(:user, :convenor)
    @unit.employ_staff(recipient, Role.convenor)
    notification, tutor_note = create_tutor_note_notification(recipient: recipient)
    add_auth_header_for(user: recipient)

    put_json "/api/unit_roles/#{tutor_note.unit_role_id}/tutor_notes/#{tutor_note.id}/mark_as_read", {}

    assert_equal 200, last_response.status
    assert_not_nil notification.reload.read_at
    assert_not tutor_note.reload.read_by_unit_role
  end

  def test_the_tutor_a_note_is_about_still_marks_it_read_for_their_role
    notification, tutor_note = create_tutor_note_notification(recipient: @tutor)
    add_auth_header_for(user: @tutor)

    put_json "/api/unit_roles/#{tutor_note.unit_role_id}/tutor_notes/#{tutor_note.id}/mark_as_read", {}

    assert_equal 200, last_response.status
    assert_not_nil notification.reload.read_at
    assert tutor_note.reload.read_by_unit_role
  end

  def test_a_kind_switched_off_in_app_is_hidden_but_still_emailed
    settings = NotificationSetting.for(@student)
    settings.update!(channels: settings.channels.merge('new_task_comment' => ['email']))

    get '/api/notifications'

    assert_equal 200, last_response.status
    assert_empty last_response_body['groups']
    assert_equal 0, last_response_body['unread_count']

    # The event is still on the ledger, waiting for the digest to pick it up.
    assert_equal 1, @student.received_notifications.email_pending.where(kind: 'new_task_comment').count
  end

  def test_settings_start_from_the_defaults
    get '/api/notification_settings'

    assert_equal 200, last_response.status
    assert_equal 'weekly', last_response_body['digest_frequency']
    assert_equal 4, last_response_body['digest_interval_hours']
    assert_equal '07:00', last_response_body['digest_start_time']
    assert_equal '22:00', last_response_body['digest_end_time']
    assert_equal NotificationSetting.default_digest_timezone, last_response_body['digest_timezone']
    assert_equal %w[in_app email], last_response_body.dig('channels', 'new_task_comment')
    assert_equal %w[in_app email], last_response_body.dig('channels', 'feedback_warning')
    assert_equal %w[in_app email], last_response_body.dig('channels', 'weekly_summary')
    assert_empty last_response_body['units']
    assert_empty last_response_body['email_disabled_unit_ids']
  end

  def test_settings_list_the_users_units_with_email_digests_disabled
    @unit.update!(send_notifications: false)
    FactoryBot.create(:unit, send_notifications: false, with_students: false)

    get '/api/notification_settings'

    assert_equal [@unit.id], last_response_body['email_disabled_unit_ids']
  end

  def test_updating_settings_stores_the_schedule_and_the_units_that_differ
    put_json '/api/notification_settings',
             channels: { new_task_comment: ['in_app'] },
             digest_frequency: 'daily',
             digest_interval_hours: 6,
             digest_start_time: '09:00',
             digest_end_time: '21:00',
             digest_time: '10:30',
             digest_weekday: 1,
             units: [{ unit_id: @unit.id, muted: true }]

    assert_equal 200, last_response.status
    assert_equal 'daily', last_response_body['digest_frequency']
    assert_equal 6, last_response_body['digest_interval_hours']
    assert_equal '09:00', last_response_body['digest_start_time']
    assert_equal '21:00', last_response_body['digest_end_time']
    assert_equal NotificationSetting.default_digest_timezone, last_response_body['digest_timezone']
    assert_equal ['in_app'], last_response_body.dig('channels', 'new_task_comment')
    assert_equal [{ 'unit_id' => @unit.id, 'muted' => true, 'channels' => nil }], last_response_body['units']
  end

  def test_updating_settings_drops_units_that_no_longer_differ
    NotificationUnitOverride.create!(user: @student, unit: @unit, muted: true)

    put_json '/api/notification_settings',
             channels: { new_task_comment: ['in_app'] },
             digest_frequency: 'daily',
             digest_time: '10:30',
             digest_weekday: 1,
             units: []

    assert_equal 200, last_response.status
    assert_empty @student.notification_unit_overrides.reload
  end

  def test_updating_settings_ignores_units_the_user_cannot_access
    inaccessible = FactoryBot.create(:unit, with_students: false, task_count: 0)

    put_json '/api/notification_settings',
             channels: { new_task_comment: ['in_app'] },
             digest_frequency: 'daily',
             digest_time: '10:30',
             digest_weekday: 1,
             units: [{ unit_id: inaccessible.id, muted: true }]

    assert_equal 200, last_response.status
    assert_empty last_response_body['units']
  end

  def test_updating_settings_rejects_an_unknown_frequency
    put_json '/api/notification_settings', digest_frequency: 'fortnightly'

    assert_equal 400, last_response.status
  end

  def test_updating_settings_rejects_an_unknown_digest_interval
    put_json '/api/notification_settings', digest_interval_hours: 5

    assert_equal 400, last_response.status
  end

  def test_updating_settings_leaves_out_what_was_not_sent
    put_json '/api/notification_settings', digest_frequency: 'daily'
    NotificationUnitOverride.create!(user: @student, unit: @unit, muted: true)

    # The client only sends what changed, so an absent key must not clear anything.
    put_json '/api/notification_settings', digest_time: '06:00'

    assert_equal 200, last_response.status
    assert_equal 'daily', last_response_body['digest_frequency']
    assert_equal '06:00', last_response_body['digest_time']
    assert_equal 1, @student.notification_unit_overrides.reload.count
  end

  private

  def create_tutor_note_notification(recipient:)
    unit_role = @unit.unit_role_for(@tutor)
    author = FactoryBot.create(:user, :convenor)
    @unit.employ_staff(author, Role.convenor)
    tutor_note = unit_role.add_tutor_note(author, 'Please review this moderation note', @task.id)
    notification = Notification.create_for_tutor_note(tutor_note, recipient, 'moderation_note_added')

    [notification, tutor_note]
  end
end
