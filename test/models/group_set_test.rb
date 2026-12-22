require 'test_helper'

class GroupSetModelTest < ActiveSupport::TestCase

  def test_default_create
    group_set = FactoryBot.create(:group_set)
    assert group_set.valid?
  end

  def test_group_set_exists_in_unit
    unit = FactoryBot.create(:unit, with_students: false)
    group_set = FactoryBot.create(:group_set, unit: unit)
    assert_includes(unit.group_sets, group_set)
  end

  def test_new_group_sets_are_direct_and_get_a_seed
    group_set = FactoryBot.create(:group_set)

    assert group_set.direct?
    assert_not_nil group_set.allocation_seed
  end

  def test_students_only_create_and_join_groups_in_direct_sets
    group_set = FactoryBot.create(:group_set)
    assert_includes student_permissions(group_set), :create_group
    assert_includes student_permissions(group_set), :join_group

    group_set.update!(allocation_type: :preferential)
    assert_not_includes student_permissions(group_set), :create_group
    assert_not_includes student_permissions(group_set), :join_group

    group_set.update!(allocation_type: :direct)
    assert_includes student_permissions(group_set), :create_group
  end

  def test_allocation_type_cannot_change_after_allocation
    group_set = FactoryBot.create(:group_set, allocation_type: :preferential, allocated_at: Time.zone.now)
    group_set.allocation_type = :direct

    assert_not group_set.valid?
  end

  def test_preference_status_follows_the_deadline
    group_set = FactoryBot.create(:group_set, allocation_type: :preferential, preferences_due_at: Time.zone.now + 1.day)

    assert_equal :open, group_set.preference_status
    assert_equal :closed, group_set.preference_status(Time.zone.now + 2.days)

    group_set.update!(allocated_at: Time.zone.now)
    assert_equal :allocated, group_set.preference_status
    assert_nil FactoryBot.create(:group_set).preference_status
  end

  def test_preferences_can_open_on_a_start_date
    group_set = FactoryBot.create(
      :group_set,
      allocation_type: :preferential,
      preferences_open_at: Time.zone.now + 1.day,
      preferences_due_at: Time.zone.now + 3.days
    )

    assert_equal :not_open, group_set.preference_status
    assert_equal :open, group_set.preference_status(Time.zone.now + 2.days)
  end

  def test_preferences_must_open_before_they_close
    group_set = FactoryBot.build(
      :group_set,
      allocation_type: :preferential,
      preferences_open_at: Time.zone.now + 2.days,
      preferences_due_at: Time.zone.now + 1.day
    )

    assert_not group_set.valid?
  end

  private

  def student_permissions(group_set)
    group_set.specific_permission_hash(:student, GroupSet.permissions, nil)
  end
end
