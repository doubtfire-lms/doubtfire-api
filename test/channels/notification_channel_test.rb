require "test_helper"

class NotificationChannelTest < ActionCable::Channel::TestCase
  include ActionCable::TestHelper

  setup do
    @unit = FactoryBot.create(:unit, task_count: 1)
    @project = @unit.active_projects.first
    @task = @project.task_for_task_definition(@unit.task_definitions.first)
    @student = @project.student
    @tutor = @project.tutor_for(@task.task_definition)
  end

  def test_streams_current_users_notifications
    stub_connection current_user: @student

    subscribe

    assert_has_stream NotificationChannel.stream_name(@student.id)
  end

  def test_new_notification_pings_recipient
    assert_broadcast_on(NotificationChannel.stream_name(@student.id), { event: 'notification_created' }) do
      @task.add_text_comment(@tutor, 'Please revise this section')
    end
  end

  def test_no_ping_when_no_notification_is_created
    @unit.update!(active: false)

    assert_no_broadcasts(NotificationChannel.stream_name(@student.id)) do
      @task.add_text_comment(@tutor, 'Please revise this section')
    end
  end
end
