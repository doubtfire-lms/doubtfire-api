require "test_helper"

class NotificationChannelTest < ActionCable::Channel::TestCase
  include ActionCable::TestHelper

  setup do
    @unit = FactoryBot.create(:unit, :single_student, task_count: 1)
    @project = @unit.active_projects.first
    @task = @project.task_for_task_definition(@unit.task_definitions.first)
    @student = @project.student
    @tutor = @project.tutor_for(@task.task_definition)
    @stream = NotificationChannel.stream_name(@student.id)
    @ping = { event: 'unread_count_changed' }
  end

  def test_streams_current_users_notifications
    stub_connection current_user: @student

    subscribe

    assert_has_stream @stream
  end

  def test_new_notification_pings_recipient
    assert_broadcast_on(@stream, @ping) do
      @task.add_text_comment(@tutor, 'Please revise this section')
    end
  end

  def test_no_ping_when_no_notification_is_created
    @unit.update!(active: false)

    assert_no_broadcasts(@stream) do
      @task.add_text_comment(@tutor, 'Please revise this section')
    end
  end

  def test_marking_read_pings_recipient
    @task.add_text_comment(@tutor, 'Please revise this section')

    assert_broadcast_on(@stream, @ping) do
      Notification.mark_task_read(@student, @task)
    end
  end

  def test_no_ping_when_nothing_was_unread
    assert_no_broadcasts(@stream) do
      Notification.mark_task_read(@student, @task)
    end
  end

  def test_reopening_a_comment_pings_recipient
    comment = @task.add_text_comment(@tutor, 'Please revise this section')
    Notification.mark_task_read(@student, @task)

    assert_broadcast_on(@stream, @ping) do
      Notification.reopen_from_comment(comment, @student)
    end
  end

  def test_destroying_an_unread_notification_pings_recipient
    comment = @task.add_text_comment(@tutor, 'Please revise this section')

    assert_broadcast_on(@stream, @ping) do
      Notification.find_by(task_comment: comment, recipient: @student).destroy!
    end
  end
end
