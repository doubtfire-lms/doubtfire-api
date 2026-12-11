require 'test_helper'

class TutorialSessionTest < ActiveSupport::TestCase
  def test_starting_the_same_week_preserves_the_session_copy_of_each_table
    campus = FactoryBot.create(:campus)
    building = campus.buildings.create!(code: '94', full_name: 'Building 94')
    floor = building.building_floors.create!(code: 'G', display_name: 'Ground Floor', level: 0)
    room = floor.rooms.create!(room_code: 'G01')
    layout = room.room_layouts.create!(source: 'floor', created_by: FactoryBot.create(:user, :admin))
    room.update!(active_room_layout: layout)
    source_table = layout.room_tables.create!(label: '4', x: 0.25, y: 0.5)
    tutorial = FactoryBot.create(:tutorial, campus: campus, room: room)
    week = Date.new(2026, 12, 7)

    session = TutorialSession.start!(tutorial: tutorial, week_start_on: week)
    copy = session.tutorial_session_tables.sole
    assert_equal room, session.room
    assert_equal layout, session.room_layout
    assert_equal source_table, copy.room_table
    assert_equal [source_table.label, source_table.x, source_table.y], [copy.label, copy.x, copy.y]

    copy.update!(x: 0.75, access: :closed)
    reopened = TutorialSession.start!(tutorial: tutorial, week_start_on: week)
    assert_equal session.id, reopened.id
    assert reopened.tutorial_session_tables.sole.access_closed?
    assert_equal BigDecimal('0.25'), source_table.reload.x
  end
end
