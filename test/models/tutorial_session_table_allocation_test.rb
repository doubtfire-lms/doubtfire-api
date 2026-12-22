require 'test_helper'

class TutorialSessionTableAllocationTest < ActiveSupport::TestCase
  setup do
    @tutorial = FactoryBot.create(:tutorial)
    @tutor = @tutorial.unit.convenors.first.user
    travel_to TutorialTimetable::Schedule.new(@tutorial).starts_at - 10.minutes
    @session = TutorialSession.start!(tutorial: @tutorial, user: @tutor)
    @table = @session.tutorial_session_tables.create!(label: 'A1', x: 0.25, y: 0.5)
    @other = @session.tutorial_session_tables.create!(label: 'B2', x: 0.75, y: 0.5, access: :assigned_only)
    @project = enrolled_project
  end

  def test_allocations_can_share_a_table_without_creating_attendance
    @session.allocate_table!(project: @project, table: @table, allocated_by: @tutor)
    @session.allocate_table!(project: enrolled_project, table: @table, allocated_by: @tutor)

    assert_equal 2, @table.tutorial_session_table_allocations.count
    assert_empty @session.tutorial_session_participants.student
    assert_empty @table.tutorial_session_table_visits
  end

  def test_reallocation_updates_the_existing_record_and_removal_works_after_closure
    first = @session.allocate_table!(project: @project, table: @table, allocated_by: @tutor)
    assert_not first.dup.valid?
    second = @session.allocate_table!(project: @project, table: @other, allocated_by: @tutor)
    assert_equal first.id, second.id
    assert_equal @other, @session.tutorial_session_table_allocations.sole.tutorial_session_table

    @other.update!(access: :closed)
    assert_raises(TutorialSession::UnauthorizedTutor) do
      @session.remove_from_table!(project: @project, table: @other, removed_by: @project.user, allocated: true)
    end
    @session.remove_from_table!(project: @project, table: @other, removed_by: @tutor, allocated: true)
    assert_empty @session.tutorial_session_table_allocations
  end

  def test_closed_table_cannot_replace_an_existing_allocation
    allocation = @session.allocate_table!(project: @project, table: @table, allocated_by: @tutor)
    @other.update!(access: :closed)
    assert_raises(ActiveRecord::RecordInvalid) do
      @session.allocate_table!(project: @project, table: @other, allocated_by: @tutor)
    end
    assert_equal @table, allocation.reload.tutorial_session_table
  end

  def test_only_unit_staff_can_allocate_enrolled_projects
    outsider = FactoryBot.create(:user, :tutor)
    assert_raises(ActiveRecord::RecordInvalid) do
      @session.allocate_table!(project: @project, table: @table, allocated_by: outsider)
    end

    unenrolled = FactoryBot.create(:project, unit: @tutorial.unit, campus: @tutorial.campus)
    [unenrolled, FactoryBot.create(:project)].each do |project|
      assert_raises(ActiveRecord::RecordInvalid) do
        @session.allocate_table!(project: project, table: @table, allocated_by: @tutor)
      end
    end
  end

  def test_table_lookup_and_allocation_are_scoped_to_the_session
    next_session = travel_to(Time.current + 1.week) do
      TutorialSession.start!(tutorial: @tutorial, user: @tutor)
    end
    other_table = next_session.tutorial_session_tables.create!(label: 'C3', x: 0.5, y: 0.5)

    assert_equal @table, @session.table_for_label!(' a1 ')
    assert_raises(ActiveRecord::RecordNotFound) { @session.table_for_label!('C3') }
    assert_raises(ActiveRecord::RecordInvalid) do
      @session.allocate_table!(project: @project, table: other_table, allocated_by: @tutor)
    end
  end

  private

  def enrolled_project
    project = FactoryBot.create(:project, unit: @tutorial.unit, campus: @tutorial.campus)
    @tutorial.tutorial_enrolments.create!(project: project)
    project
  end
end
