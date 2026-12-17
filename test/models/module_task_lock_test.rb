require 'test_helper'

class ModuleTaskLockTest < ActiveSupport::TestCase
  def test_nested_transitions_reuse_the_lock_only_in_the_owning_fiber
    shared = Task.new(id: 101)
    placement = Task.new(shared_task: shared)
    lock_count = 0
    take_lock = lambda do |&block|
      lock_count += 1
      block.call
    end

    shared.stub(:with_lock, take_lock) do
      placement.stub(:transition_role_for, nil) do
        assert_raises(ActiveRecord::RecordInvalid) do
          placement.with_shared_task_transition_lock do
            placement.trigger_transition
            assert_equal 1, lock_count

            Fiber.new { placement.trigger_transition }.resume
            assert_equal 2, lock_count
            raise ActiveRecord::RecordInvalid
          end
        end

        placement.trigger_transition
        assert_equal 3, lock_count
      end
    end
  end

  def test_failed_sync_clears_the_guard_without_affecting_other_fibers
    placement = Task.new(shared_task: Task.new(id: 102))
    missing_placement = lambda do
      assert ModuleTaskSync.active?
      assert_not Fiber.new { ModuleTaskSync.active? }.resume
      raise ActiveRecord::RecordNotFound
    end

    placement.stub(:lock!, missing_placement) do
      assert_raises(ActiveRecord::RecordNotFound) { ModuleTaskSync.resume!(placement) }
    end
    assert_not ModuleTaskSync.active?
  end
end
