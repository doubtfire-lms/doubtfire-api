require 'test_helper'

class ModuleTaskLockTest < ActiveSupport::TestCase
  def test_assessment_locks_the_shared_task_then_the_placement_before_checking_permissions
    shared = Task.new(id: 101)
    placement = Task.new(shared_task: shared)
    steps = []
    check_role = lambda do |*_args|
      steps << :check_role
      nil
    end

    shared.stub(:lock!, ->(*) { steps << :shared }) do
      placement.stub(:lock!, -> { steps << :placement }) do
        placement.stub(:transition_role_for, check_role) do
          assert_nil placement.trigger_assessment_transition
          assert_equal %i[shared placement check_role], steps

          steps.clear
          assert_nil placement.trigger_transition
          assert_equal %i[shared check_role], steps
        end
      end
    end
  end

  def test_upload_locks_before_setting_the_submission_dates_and_does_not_lock_again_for_the_transition
    definition = TaskDefinition.new(unit: Unit.new(learning_module: true))
    task = Task.new(task_definition: definition, task_status: TaskStatus.not_started)
    lock_dates = []
    check_role = lambda do |*_args|
      assert_predicate task, :file_uploaded_at?
      assert_equal task.file_uploaded_at, task.submission_date
      raise ActiveRecord::RecordInvalid
    end

    task.stub(:lock!, ->(*) { lock_dates << task.file_uploaded_at }) do
      task.stub(:transition_role_for, check_role) do
        assert_raises(ActiveRecord::RecordInvalid) { task.create_submission_and_trigger_state_change(User.new) }
      end
    end
    assert_equal [nil], lock_dates
  end
end
