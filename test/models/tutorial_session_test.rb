require 'test_helper'

class TutorialSessionTest < ActiveSupport::TestCase
  setup do
    @tutorial = FactoryBot.create(:tutorial, campus: nil, meeting_day: 'Monday', meeting_time: '10:00', duration_minutes: 120)
    @convenor = @tutorial.unit.convenors.first.user
    @starts_at = Time.zone.local(2026, 12, 7, 10)
    travel_to @starts_at
  end

  def test_access_windows_and_roomless_lookup
    travel_to @starts_at - 16.minutes
    assert_nil TutorialSession.current_for(@tutorial)
    assert_raises(TutorialSession::OutsideScheduledWindow) { enter_room }

    travel_to @starts_at - 15.minutes
    session = enter_room
    assert_equal session, TutorialSession.current_for(@tutorial)
    assert_empty session.tutorial_session_tables
    assert session.tutor_accessible?
    assert_not session.queue_open?

    travel_to @starts_at
    assert session.queue_open?
    travel_to @starts_at + 2.hours
    assert_not session.tutor_accessible?
    assert_not session.queue_open?
  end

  def test_staff_share_the_session_but_leave_and_rejoin_independently
    tutor = FactoryBot.create(:user, :tutor)
    @tutorial.unit.employ_staff(tutor, Role.tutor)
    session = enter_room(tutor)
    first = session.tutorial_session_participants.sole
    assert_equal tutor, first.user
    assert_equal session, enter_room
    second = session.tutorial_session_participants.find_by!(user: @convenor)
    assert_equal session, enter_room(tutor)
    assert_equal 1, first.tutorial_session_participant_visits.count

    session.leave!(tutor)
    assert_not first.present_in_session?
    assert second.present_in_session?
    assert_nil session.closed_at
    assert_equal session, enter_room(tutor)
    assert_equal 2, first.tutorial_session_participant_visits.count
  end

  def test_only_unit_staff_can_start_or_join
    outsider = FactoryBot.create(:user, :tutor)
    student = FactoryBot.create(:user, :student)
    assert_raises(TutorialSession::UnauthorizedTutor) { enter_room(outsider) }
    assert_raises(TutorialSession::UnauthorizedTutor) { enter_room(student) }
    assert_nil TutorialSession.current_for(@tutorial)

    session = enter_room
    assert_raises(TutorialSession::UnauthorizedTutor) { enter_room(outsider) }
    assert_equal @convenor, session.tutorial_session_participants.sole.user
  end

  def test_only_one_attendance_visit_can_be_open_per_participant
    session = enter_room
    participant = session.tutorial_session_participants.sole

    assert_raises(ActiveRecord::RecordNotUnique) do
      participant.tutorial_session_participant_visits.create!(started_at: Time.current)
    end
  end

  def test_delayed_closure_uses_the_scheduled_end_and_cannot_be_restarted
    session = enter_room
    visit = session.tutorial_session_participants.sole.current_visit
    session.close!
    assert_nil session.closed_at

    travel_to @starts_at + 3.hours
    2.times { session.close! }
    assert_equal @starts_at + 2.hours, session.closed_at
    assert_equal session.closed_at, visit.reload.ended_at

    travel_to @starts_at
    assert_raises(TutorialSession::OutsideScheduledWindow) { enter_room }
  end

  def test_starting_the_same_week_preserves_the_session_copy_of_each_table
    campus = FactoryBot.create(:campus)
    building = campus.buildings.create!(code: '94', full_name: 'Building 94')
    floor = building.building_floors.create!(code: 'G', display_name: 'Ground Floor', level: 0)
    room = floor.rooms.create!(room_code: 'G01')
    layout = room.room_layouts.create!(source: 'floor', created_by: FactoryBot.create(:user, :admin))
    room.update!(active_room_layout: layout)
    source_table = layout.room_tables.create!(label: '4', x: 0.25, y: 0.5)
    @tutorial.update!(campus: campus, room: room)
    travel_to TutorialTimetable::Schedule.new(@tutorial).starts_at

    session = enter_room
    copy = session.tutorial_session_tables.sole
    assert_equal room, session.room
    assert_equal layout, session.room_layout
    assert_equal source_table, copy.room_table
    assert_equal [source_table.label, source_table.x, source_table.y], [copy.label, copy.x, copy.y]

    copy.update!(x: 0.75, access: :closed)
    reopened = enter_room
    assert_equal session.id, reopened.id
    assert reopened.tutorial_session_tables.sole.access_closed?
    assert_equal BigDecimal('0.25'), source_table.reload.x
  end

  private

  def enter_room(user = @convenor)
    TutorialSession.start!(tutorial: @tutorial, user: user)
  end
end
