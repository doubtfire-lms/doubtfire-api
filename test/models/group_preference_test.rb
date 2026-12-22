require 'test_helper'

class GroupPreferenceTest < ActiveSupport::TestCase
  def setup
    @unit = FactoryBot.create(:unit, with_students: false)
    @group_set = FactoryBot.create(:group_set, unit: @unit, allocation_type: :preferential)
    @group = FactoryBot.create(:group, group_set: @group_set)
    @other_group = FactoryBot.create(:group, group_set: @group_set)
    @project = @unit.enrol_student(FactoryBot.create(:user, :student), @unit.tutorials.first.campus)
  end

  def test_preferred_needs_a_rank_and_avoid_must_not_have_one
    assert build_preference(kind: :preferred, rank: 1).valid?
    assert_not build_preference(kind: :preferred, rank: nil).valid?
    assert_not build_preference(kind: :preferred, rank: 0).valid?
    assert build_preference(kind: :avoid, rank: nil).valid?
    assert_not build_preference(kind: :avoid, rank: 1).valid?
  end

  def test_group_must_be_in_the_same_group_set
    elsewhere = FactoryBot.create(:group, group_set: FactoryBot.create(:group_set, unit: @unit))
    assert_not build_preference(group: elsewhere).valid?
  end

  def test_a_group_can_only_appear_once_per_student
    build_preference(kind: :preferred, rank: 1).save!
    assert_raises(ActiveRecord::RecordNotUnique) { build_preference(kind: :avoid, rank: nil).save! }
  end

  def test_two_groups_cannot_share_a_rank
    build_preference(rank: 1).save!
    assert_raises(ActiveRecord::RecordNotUnique) { build_preference(group: @other_group, rank: 1).save! }
  end

  def test_deleting_a_group_deletes_its_preferences
    build_preference(rank: 1).save!
    @group.destroy
    assert_equal 0, GroupPreference.where(group_id: @group.id).count
  end

  private

  def build_preference(group: @group, kind: :preferred, rank: 1)
    GroupPreference.new(group_set: @group_set, project: @project, group: group, kind: kind, rank: rank)
  end
end
