require 'test_helper'

class TutorialSessionTableVisitTest < ActiveSupport::TestCase
  setup do
    @tutorial = FactoryBot.create(:tutorial)
    @convenor = @tutorial.unit.convenors.first.user
    travel_to TutorialTimetable::Schedule.new(@tutorial).starts_at
    @session = TutorialSession.start!(tutorial: @tutorial, user: @convenor)
    @project = FactoryBot.create(:project, unit: @tutorial.unit, campus: @tutorial.campus)
    @tutorial.tutorial_enrolments.create!(project: @project)
    @participant = @session.tutorial_session_participants.create!(user: @project.user, role: :student)
    @first_table = @session.tutorial_session_tables.create!(label: '2', x: 0.25, y: 0.5)
    @next_table = @session.tutorial_session_tables.create!(label: '4', x: 0.75, y: 0.5)
  end

  def test_assigned_only_table_requires_a_matching_allocation
    @next_table.update!(access: :assigned_only)
    assert_raises(ActiveRecord::RecordInvalid) { @participant.check_in_at_table!(@next_table) }

    @session.allocate_table!(project: @project, table: @next_table, allocated_by: @convenor)
    assert_raises(ActiveRecord::RecordInvalid) { @participant.check_in_at_table!(@first_table) }
    assert_empty @participant.tutorial_session_table_visits
    assert_equal @next_table, @participant.check_in_at_table!(@next_table).tutorial_session_table
  end

  def test_closed_table_rejects_new_visits_even_with_an_allocation
    current = @participant.check_in_at_table!(@first_table)
    @session.allocate_table!(project: @project, table: @next_table, allocated_by: @convenor)
    @next_table.update!(access: :closed)

    assert_raises(ActiveRecord::RecordInvalid) { @participant.check_in_at_table!(@next_table) }
    assert_equal current, @participant.current_table_visit
    assert_nil current.reload.ended_at
  end

  def test_reallocation_does_not_move_a_checked_in_student
    @session.allocate_table!(project: @project, table: @first_table, allocated_by: @convenor)
    attendance = @participant.join!
    visit = @participant.check_in_at_table!(@first_table)

    @session.allocate_table!(project: @project, table: @next_table, allocated_by: @convenor)
    assert_equal attendance, @participant.current_visit
    assert_equal visit, @participant.current_table_visit
  end

  def test_unenrolled_student_cannot_check_in_at_an_open_table
    @project.tutorial_enrolments.destroy_all
    assert_raises(ActiveRecord::RecordInvalid) { @participant.check_in_at_table!(@first_table) }
  end

  def test_moving_tables_closes_the_previous_visit_and_keeps_its_history
    first_visit = @participant.check_in_at_table!(@first_table)
    tutor = FactoryBot.create(:user, :tutor)
    next_visit = @participant.check_in_at_table!(@next_table, checked_in_by: tutor)

    assert_equal next_visit.reload.started_at, first_visit.reload.ended_at
    assert_equal @next_table, @participant.tutorial_session_table
    assert_equal tutor, next_visit.checked_in_by
    assert_equal next_visit.id, @participant.check_in_at_table!(@next_table).id

    @participant.leave_table!
    assert_nil @participant.current_table_visit
    assert_equal 2, @participant.tutorial_session_table_visits.count
  end

  def test_a_table_from_another_session_cannot_replace_the_current_visit
    current_visit = @participant.check_in_at_table!(@first_table)
    other_session = travel_to(@session.schedule.starts_at + 1.week) do
      TutorialSession.start!(tutorial: @tutorial, user: @convenor)
    end
    other_table = other_session.tutorial_session_tables.create!(label: '2', x: 0.25, y: 0.5)

    assert_raises(ActiveRecord::RecordInvalid) { @participant.check_in_at_table!(other_table) }
    assert_equal current_visit.id, @participant.current_table_visit.id
    assert_nil current_visit.reload.ended_at
  end

  def test_the_database_allows_only_one_open_visit
    @participant.check_in_at_table!(@first_table)

    assert_raises(ActiveRecord::RecordNotUnique) do
      @participant.tutorial_session_table_visits.create!(tutorial_session_table: @next_table, started_at: Time.current)
    end
  end
end
