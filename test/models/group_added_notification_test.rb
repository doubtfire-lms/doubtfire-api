require 'test_helper'

class GroupAddedNotificationTest < ActiveSupport::TestCase
  def setup
    @unit = FactoryBot.create(:unit, with_students: false)
    @campus = @unit.tutorials.first.campus
    @group_set = FactoryBot.create(:group_set, unit: @unit, allocation_type: :preferential)
    @first_group = FactoryBot.create(:group, group_set: @group_set)
    @keen = @unit.enrol_student(FactoryBot.create(:user, :student), @campus)
    @quiet = @unit.enrol_student(FactoryBot.create(:user, :student), @campus)
  end

  def test_students_who_entered_preferences_hear_about_new_groups
    assert GroupPreferenceList.new(@group_set, @keen).replace(preferred: [@first_group.id], avoid: [])

    FactoryBot.create(:group, group_set: @group_set)

    assert_equal 1, Notification.where(recipient: @keen.student, kind: 'group_added').count
    assert_equal 0, Notification.where(recipient: @quiet.student, kind: 'group_added').count
  end

  def test_nobody_is_told_once_preferences_have_closed
    assert GroupPreferenceList.new(@group_set, @keen).replace(preferred: [@first_group.id], avoid: [])
    @group_set.update!(preferences_due_at: Time.zone.now - 1.minute)

    FactoryBot.create(:group, group_set: @group_set)

    assert_equal 0, Notification.where(kind: 'group_added').count
  end
end
