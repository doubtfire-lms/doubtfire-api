require "test_helper"

class TaskPresenceChannelTest < ActionCable::Channel::TestCase
  include ActionCable::TestHelper

  setup do
    @unit = FactoryBot.create(:unit, student_count: 2, task_count: 1, stream_count: 0)
    @project = @unit.projects.first
    @task_definition = @unit.task_definitions.first
    @stream = TaskPresenceChannel.stream_name(@project.id, @task_definition.id)
    @tutor = @unit.main_convenor_user
    @admin = FactoryBot.create(:user, :admin)
  end

  def test_staff_watch_the_task
    stub_connection current_user: @tutor

    subscribe project_id: @project.id, task_definition_id: @task_definition.id

    assert_has_stream @stream
  end

  def test_admin_without_unit_role_can_watch
    stub_connection current_user: @admin

    subscribe project_id: @project.id, task_definition_id: @task_definition.id

    assert_has_stream @stream
  end

  def test_student_does_not_watch
    stub_connection current_user: @project.student

    subscribe project_id: @project.id, task_definition_id: @task_definition.id

    assert subscription.confirmed?
    assert_no_streams
  end

  def test_rejects_other_student
    stub_connection current_user: @unit.projects.where.not(id: @project.id).first.student

    subscribe project_id: @project.id, task_definition_id: @task_definition.id

    assert subscription.rejected?
  end

  def test_rejected_subscription_without_project_ignores_presence_actions
    stub_connection current_user: @tutor
    subscribe project_id: -1, task_definition_id: @task_definition.id

    assert subscription.rejected?
    assert_no_broadcasts(TaskPresenceChannel.stream_name(-1, @task_definition.id)) do
      subscription.viewing
      subscription.hello
    end
  end

  def test_student_typing_is_announced
    stub_connection current_user: @project.student
    subscribe project_id: @project.id, task_definition_id: @task_definition.id

    assert_broadcasts(@stream, 1) { perform :typing }
    message = JSON.parse(broadcasts(@stream).last)
    assert_equal 'typing', message['type']
    assert_equal false, message['user']['staff']
    assert_not message['user'].key?('email')
  end

  def test_student_viewing_is_not_announced
    stub_connection current_user: @project.student
    subscribe project_id: @project.id, task_definition_id: @task_definition.id

    assert_no_broadcasts(@stream) { perform :viewing }
  end

  def test_unit_staff_viewing_is_announced
    stub_connection current_user: @tutor
    subscribe project_id: @project.id, task_definition_id: @task_definition.id

    assert_broadcasts(@stream, 1) { perform :viewing }
    assert_equal true, JSON.parse(broadcasts(@stream).last)['user']['staff']
  end

  def test_admin_without_unit_role_is_never_announced
    stub_connection current_user: @admin
    subscribe project_id: @project.id, task_definition_id: @task_definition.id

    assert_no_broadcasts(@stream) do
      perform :viewing
      perform :typing
      unsubscribe
    end
  end

  def test_students_cannot_ask_others_to_announce
    stub_connection current_user: @project.student
    subscribe project_id: @project.id, task_definition_id: @task_definition.id

    assert_no_broadcasts(@stream) { perform :hello }
  end

  def test_floods_are_capped_after_the_burst
    stub_connection current_user: @project.student
    subscribe project_id: @project.id, task_definition_id: @task_definition.id

    freeze_time do
      assert_broadcasts(@stream, TaskPresenceChannel::RATE_BURST) do
        (TaskPresenceChannel::RATE_BURST + 5).times { perform :typing }
      end

      travel 3.seconds
      assert_broadcasts(@stream, 3) { 10.times { perform :typing } }
    end
  end

  def test_leaving_is_announced_even_when_rate_limited
    stub_connection current_user: @project.student
    subscribe project_id: @project.id, task_definition_id: @task_definition.id

    freeze_time do
      TaskPresenceChannel::RATE_BURST.times { perform :typing }

      assert_broadcasts(@stream, 1) { unsubscribe }
    end
  end

  def test_leaving_is_announced
    stub_connection current_user: @tutor
    subscribe project_id: @project.id, task_definition_id: @task_definition.id

    assert_broadcasts(@stream, 1) { unsubscribe }
  end

  def test_each_subscription_keeps_its_own_presence_id
    stub_connection current_user: @tutor
    subscribe project_id: @project.id, task_definition_id: @task_definition.id

    perform :viewing
    first_presence_id = JSON.parse(broadcasts(@stream).last)['presence_id']
    assert first_presence_id.present?

    unsubscribe
    assert_equal first_presence_id, JSON.parse(broadcasts(@stream).last)['presence_id']

    subscribe project_id: @project.id, task_definition_id: @task_definition.id
    perform :viewing
    assert_not_equal first_presence_id, JSON.parse(broadcasts(@stream).last)['presence_id']
  end
end
