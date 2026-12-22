require 'test_helper'

class TutorialSessionsApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  setup do
    @tutorial = FactoryBot.create(:tutorial, campus: nil, meeting_day: 'Monday', meeting_time: '10:00', duration_minutes: 120)
    @convenor = @tutorial.unit.convenors.first.user
    @tutor = FactoryBot.create(:user, :tutor)
    @tutorial.unit.employ_staff(@tutor, Role.tutor)
    @current = "/api/tutorials/#{@tutorial.id}/sessions/current"
    @start = Time.zone.local(2026, 12, 7, 10)
    travel_to @start
    add_auth_header_for(user: @tutor)
  end

  def test_lookup_does_not_create_a_session_and_join_is_shared
    get @current
    assert_equal 204, last_response.status
    assert_empty @tutorial.tutorial_sessions

    post "#{@current}/join"
    assert_equal 200, last_response.status, last_response.body
    id = last_response_body.fetch('id')
    assert_empty last_response_body.fetch('tables')
    post "#{@current}/join"
    assert_equal 200, last_response.status
    assert_equal 1, TutorialSession.find(id).tutorial_session_participants.sole.tutorial_session_participant_visits.count

    add_auth_header_for(user: @convenor)
    post "#{@current}/join"
    assert_equal id, last_response_body.fetch('id')
    get @current
    assert_equal [@tutor.id, @convenor.id], last_response_body.fetch('participants').pluck('user_id')

    post "/api/tutorial_sessions/#{id}/leave"
    assert_equal 204, last_response.status
    get "/api/tutorial_sessions/#{id}"
    assert_equal [@tutor.id], last_response_body.fetch('participants').pluck('user_id')
  end

  def test_any_present_tutor_can_start_once_for_everyone
    path = join_session
    assert_nil last_response_body.fetch('started_at')
    assert_not last_response_body.fetch('queue_open')

    add_auth_header_for(user: @convenor)
    post "#{path}/start"
    assert_equal 409, last_response.status
    assert_equal path, join_session
    post "#{path}/start"
    assert_equal 200, last_response.status
    started_at = last_response_body.fetch('started_at')
    assert_equal @start, Time.zone.parse(started_at)
    assert last_response_body.fetch('queue_open')

    travel_to @start + 1.minute
    add_auth_header_for(user: @tutor)
    get path
    assert_equal started_at, last_response_body.fetch('started_at')
    post "#{path}/start"
    assert_equal 200, last_response.status
    assert_equal started_at, last_response_body.fetch('started_at')
  end

  def test_only_present_tutors_can_change_their_own_queue
    session = TutorialSession.start!(tutorial: @tutorial, user: @convenor)
    path = "/api/tutorial_sessions/#{session.id}"
    patch "#{path}/participation", { personal_queue_open: true }
    assert_equal 409, last_response.status

    post "#{@current}/join"
    patch "#{path}/participation", { personal_queue_open: true, user_id: @convenor.id }
    assert_equal 200, last_response.status, last_response.body
    assert_equal @tutor.id, last_response_body.fetch('user_id')
    assert last_response_body.fetch('personal_queue_open')
    assert_not session.tutorial_session_participants.find_by!(user: @convenor).personal_queue_open?

    post "#{path}/start"
    assert_equal 200, last_response.status
    session.reload
    student = session.tutorial_session_participants.create!(user: FactoryBot.create(:user, :student), role: :student)
    entry = student.tutorial_queue_entries.create!(tutorial_session: session, tutor: @tutor, queued_by: student.user)
    patch "#{path}/participation", { personal_queue_open: false }
    assert_equal 200, last_response.status, last_response.body
    assert_not last_response_body.fetch('personal_queue_open')
    assert_equal @tutor.id, entry.reload.tutor_id
    assert entry.waiting?

    post "#{path}/leave"
    assert_equal 204, last_response.status
    assert_nil entry.reload.tutor_id
    patch "#{path}/participation", { personal_queue_open: true }
    assert_equal 409, last_response.status
  end

  def test_schedule_limits_writes_and_live_presence
    travel_to @start - 16.minutes
    post "#{@current}/join"
    assert_equal 409, last_response.status
    travel_to @start - 15.minutes
    post "#{@current}/join"
    assert_equal 200, last_response.status, last_response.body
    assert last_response_body.fetch('tutor_accessible')
    assert_not last_response_body.fetch('queue_open')
    path = "/api/tutorial_sessions/#{last_response_body.fetch('id')}"

    travel_to @start + 2.hours
    add_auth_header_for(user: @tutor)
    get path
    assert_equal 200, last_response.status, last_response.body
    assert_empty last_response_body.fetch('participants')
    post "#{path}/start"
    assert_equal 409, last_response.status
    patch "#{path}/participation", { personal_queue_open: true }
    assert_equal 409, last_response.status
    post "#{path}/leave"
    assert_equal 409, last_response.status
  end

  def test_another_units_tutor_cannot_access_any_session_route
    session = TutorialSession.start!(tutorial: @tutorial, user: @convenor)
    path = "/api/tutorial_sessions/#{session.id}"
    add_auth_header_for(user: FactoryBot.create(:user, :tutor))
    get @current
    assert_equal 403, last_response.status
    post "#{@current}/join"
    assert_equal 403, last_response.status
    get path
    assert_equal 403, last_response.status
    post "#{path}/start"
    assert_equal 403, last_response.status
    patch "#{path}/participation", { personal_queue_open: true }
    assert_equal 403, last_response.status
    post "#{path}/leave"
    assert_equal 403, last_response.status
    get "#{path}/allocations"
    assert_equal 403, last_response.status
    patch "#{path}/tables/1", { access: 'closed', previous_access: 'open' }
    assert_equal 403, last_response.status
    put "#{path}/allocations/1", { table_id: 1 }
    assert_equal 403, last_response.status
    delete "#{path}/tables/1/students/1", { allocated: true }
    assert_equal 403, last_response.status
    assert_plan_access(path, 403)
  end

  def test_preparation_allows_allocations_and_detects_conflicting_edits
    travel_to @start - 15.minutes
    add_auth_header_for(user: @tutor)
    path = join_session
    session = @tutorial.tutorial_sessions.sole
    first = session.tutorial_session_tables.create!(label: '1', x: 0.2, y: 0.5)
    second = session.tutorial_session_tables.create!(label: '2', x: 0.8, y: 0.5)
    project = FactoryBot.create(:project, unit: @tutorial.unit)
    @tutorial.tutorial_enrolments.create!(project: project)
    other = FactoryBot.create(:project, unit: @tutorial.unit)
    allocation = "#{path}/allocations/#{project.id}"

    patch "#{path}/tables/#{first.id}", { access: 'assigned_only', previous_access: 'open' }
    assert_equal 204, last_response.status
    patch "#{path}/tables/#{first.id}", { access: 'closed', previous_access: 'open' }
    assert_equal 409, last_response.status
    put "#{path}/allocations/#{other.id}", { table_id: first.id }
    assert_equal 404, last_response.status
    put allocation, { table_id: first.id }
    assert_equal 204, last_response.status
    get "#{path}/allocations"
    assert_equal 200, last_response.status
    student = last_response_body.sole
    assert_equal project.id, student.fetch('project_id')
    assert_equal first.id, student.fetch('table_id')
    assert_nil student.fetch('current_table_id')
    assert_nil session.reload.started_at
    assert_empty session.tutorial_session_participants.student

    put allocation, { table_id: second.id }
    assert_equal 409, last_response.status
    put allocation, { table_id: second.id, previous_table_id: first.id }
    assert_equal 204, last_response.status
    delete "#{path}/tables/#{first.id}/students/#{project.id}", { allocated: true }
    assert_equal 409, last_response.status
    delete "#{path}/tables/#{second.id}/students/#{project.id}", { allocated: true }
    assert_equal 204, last_response.status
    assert_empty session.tutorial_session_table_allocations
  end

  def test_removal_only_affects_the_selected_tables_visit_and_allocation
    path = join_session
    session = @tutorial.tutorial_sessions.sole
    session.update!(started_at: @start)
    first = session.tutorial_session_tables.create!(label: 'A', x: 0.2, y: 0.5)
    second = session.tutorial_session_tables.create!(label: 'B', x: 0.8, y: 0.5)
    project = FactoryBot.create(:project, unit: @tutorial.unit)
    @tutorial.tutorial_enrolments.create!(project: project)
    student = session.tutorial_session_participants.create!(role: :student, user: project.user)
    visit = student.check_in_at_table!(first)
    session.allocate_table!(project: project, table: second, allocated_by: @tutor)

    get "#{path}/allocations"
    assert_equal visit.id, last_response_body.sole.fetch('current_visit_id')

    removal = "#{path}/tables/#{first.id}/students/#{project.id}"
    delete removal, { allocated: false, visit_id: visit.id + 1 }
    assert_equal 409, last_response.status
    assert_nil visit.reload.ended_at
    delete removal, { allocated: false, visit_id: visit.id }
    assert_equal 204, last_response.status
    assert_equal @start, visit.reload.ended_at
    get "#{path}/allocations"
    row = last_response_body.sole
    assert_equal second.id, row.fetch('table_id')
    assert_nil row.fetch('current_table_id')

    student.check_in_at_table!(second)
    session.allocate_table!(project: project, table: first, allocated_by: @tutor)
    delete removal, { allocated: true }
    assert_equal 204, last_response.status
    assert_equal second, student.tutorial_session_table
    assert_empty session.tutorial_session_table_allocations.reload

    session.allocate_table!(project: project, table: second, allocated_by: @tutor)
    next_visit = student.current_table_visit
    removal = "#{path}/tables/#{second.id}/students/#{project.id}"
    delete removal, { allocated: false, visit_id: next_visit.id }
    assert_equal 409, last_response.status
    assert_nil next_visit.reload.ended_at
    assert_equal second, session.tutorial_session_table_allocations.reload.sole.tutorial_session_table
    delete removal, { allocated: true, visit_id: next_visit.id }
    assert_equal 204, last_response.status
    assert_empty session.tutorial_session_table_allocations.reload
    assert_nil student.current_table_visit
  end

  def test_allocations_require_a_current_tutor_visit_and_session_window
    path = join_session
    post "#{path}/leave"
    get "#{path}/allocations"
    assert_equal 409, last_response.status
    join_session
    travel_to @start + 2.hours
    add_auth_header_for(user: @tutor)
    get "#{path}/allocations"
    assert_equal 409, last_response.status
  end

  def test_reads_preserve_attendance_and_rejoining_starts_a_new_visit_with_a_closed_queue
    session = TutorialSession.start!(tutorial: @tutorial, user: @tutor)
    path = "/api/tutorial_sessions/#{session.id}"
    participant = session.tutorial_session_participants.sole
    patch "#{path}/participation", { personal_queue_open: true }
    assert_equal 200, last_response.status

    get path
    assert_equal 200, last_response.status
    assert_equal @start, Time.zone.parse(last_response_body.fetch('starts_at'))
    assert_equal @start + 2.hours, Time.zone.parse(last_response_body.fetch('ends_at'))
    assert_not last_response_body.fetch('queue_open')
    assert last_response_body.fetch('participants').sole.fetch('personal_queue_open')
    assert_equal 1, participant.tutorial_session_participant_visits.count

    post "#{path}/leave"
    assert_equal 204, last_response.status
    assert_empty participant.tutorial_session_participant_visits.current
    post "#{@current}/join"
    assert_equal 200, last_response.status
    assert_equal session.id, last_response_body.fetch('id')
    assert_not last_response_body.fetch('participants').sole.fetch('personal_queue_open')
    assert_equal 2, participant.tutorial_session_participant_visits.count
  end

  def test_roomless_session_has_no_layout_or_images
    path = join_session
    get "#{path}/layout"
    assert_equal 204, last_response.status
    assert_empty last_response.body
    get "#{path}/layout/image"
    assert_equal 404, last_response.status
    get "#{path}/layout/layers/1/image"
    assert_equal 404, last_response.status
  end

  def test_session_without_a_layout_does_not_pick_up_a_later_room_plan
    room = create_room
    path = join_session
    layout = room.room_layouts.create!(source: 'floor', created_by: @convenor)
    layout.room_tables.create!(label: 'A', x: 0.25, y: 0.75)
    room.update!(active_room_layout: layout)

    get path
    assert_equal 200, last_response.status
    assert_equal room.id, last_response_body.fetch('room_id')
    assert_nil last_response_body.fetch('room_layout_id')
    assert_empty last_response_body.fetch('tables')
    get "#{path}/layout"
    assert_equal 204, last_response.status
  end

  def test_plan_reads_require_a_current_tutor_visit_within_the_access_window
    room = create_room
    layout = room.room_layouts.create!(source: 'floor', created_by: @convenor)
    room.update!(active_room_layout: layout)
    path = join_session
    add_auth_header_for(user: @convenor)
    assert_plan_access(path, 403)
    add_auth_header_for(user: @tutor)
    get "#{path}/layout"
    assert_equal 200, last_response.status
    post "#{path}/leave"
    assert_equal 204, last_response.status
    assert_plan_access(path, 403)

    assert_equal path, join_session
    travel_to @start + 2.hours
    add_auth_header_for(user: @tutor)
    assert_plan_access(path, 409)
  end

  def test_room_image_and_table_snapshot_follow_the_session_after_the_active_plan_changes
    with_plan_storage do
      room = create_room
      layout = room.room_layouts.create!(source: 'image', created_by: @convenor, rotation: 90, scale: 1.25,
                                         image_file_key: write_plan('room-layouts'))
      table = layout.room_tables.create!(label: 'A', x: 0.25, y: 0.75)
      room.update!(active_room_layout: layout)
      path = join_session
      table.update!(label: 'B', x: 0.5)
      room.update!(active_room_layout: room.room_layouts.create!(source: 'floor', created_by: @convenor))

      get "#{path}/layout"
      assert_equal 200, last_response.status, last_response.body
      assert_equal [layout.id, 'image', 90, 1.25, []], last_response_body.values_at('id', 'source', 'rotation', 'scale', 'layers')
      assert_empty last_response_body.keys & %w[image_file_key tables lock_version]
      get "#{path}/layout/image"
      assert_equal 200, last_response.status
      assert_equal PLAN_IMAGE, last_response.body
      assert_equal 'private, no-store', last_response.headers.fetch('Cache-Control')
      get "#{path}/layout/layers/1/image"
      assert_equal 404, last_response.status

      FileUtils.rm_f(RoomPlanImage.path(layout.image_file_key))
      get "#{path}/layout/image"
      assert_equal 404, last_response.status
      layout.destroy!
      get "#{path}/layout"
      assert_equal 204, last_response.status
      get path
      assert_equal 200, last_response.status
      assert_equal ['A', 0.25, 0.75, 'open'], last_response_body.fetch('tables').sole.values_at('label', 'x', 'y', 'access')
    end
  end

  def test_floor_plan_exposes_ordered_layers_and_only_serves_images_from_that_floor
    with_plan_storage do
      room = create_room
      floor = room.building_floor
      other_floor = floor.building.building_floors.create!(code: '1', display_name: 'First', level: 1)
      top = floor.floor_plan_layers.create!(position: 1, name: 'Top', file_key: write_plan('floor-plans'))
      base = floor.floor_plan_layers.create!(position: 0, name: 'Base', file_key: write_plan('floor-plans'), offset_x: 0.1, opacity: 0.5)
      other = other_floor.floor_plan_layers.create!(position: 0, name: 'Other', file_key: write_plan('floor-plans'))
      layout = room.room_layouts.create!(source: 'floor', created_by: @convenor)
      points = [{ x: 0.1, y: 0.2 }, { x: 0.4, y: 0.2 }, { x: 0.4, y: 0.6 }]
      points.each_with_index { |point, position| layout.room_mask_points.create!(**point, position: position) }
      room.update!(active_room_layout: layout)
      path = join_session

      get "#{path}/layout"
      assert_equal 200, last_response.status, last_response.body
      assert_equal points.map(&:stringify_keys), last_response_body.fetch('mask_points')
      layers = last_response_body.fetch('layers')
      assert_equal [base.id, top.id], layers.pluck('id')
      assert_equal [0.1, 0.5], layers.first.values_at('offset_x', 'opacity')
      assert_not layers.first.key?('file_key')
      get "#{path}/layout/image"
      assert_equal 404, last_response.status
      get "#{path}/layout/layers/#{other.id}/image"
      assert_equal 404, last_response.status

      image_path = "#{path}/layout/layers/#{base.id}/image"
      get image_path
      assert_equal 200, last_response.status
      assert_equal PLAN_IMAGE, last_response.body
      assert_equal 'private, no-cache', last_response.headers.fetch('Cache-Control')
      etag = last_response.headers.fetch('ETag')
      get image_path, {}, { 'HTTP_IF_NONE_MATCH' => etag }
      assert_equal 304, last_response.status
      post "#{path}/leave"
      get image_path, {}, { 'HTTP_IF_NONE_MATCH' => etag }
      assert_equal 403, last_response.status
    end
  end

  private

  PLAN_IMAGE = '<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"/>'.freeze

  def join_session
    post "#{@current}/join"
    assert_equal 200, last_response.status, last_response.body
    "/api/tutorial_sessions/#{last_response_body.fetch('id')}"
  end

  def assert_plan_access(path, expected_status)
    %w[layout layout/image layout/layers/1/image].each do |endpoint|
      get "#{path}/#{endpoint}"
      assert_equal expected_status, last_response.status, endpoint
    end
  end

  def create_room
    building = FactoryBot.create(:campus).buildings.create!(code: '94', full_name: 'Building 94')
    floor = building.building_floors.create!(code: 'G', display_name: 'Ground', level: 0)
    room = floor.rooms.create!(room_code: 'G01')
    @tutorial.update!(room: room)
    room
  end

  def with_plan_storage(&block)
    Dir.mktmpdir do |storage|
      FileHelper.stub(:student_work_dir, storage, &block)
    end
  end

  def write_plan(directory)
    key = "#{directory}/#{SecureRandom.uuid}.svg"
    path = RoomPlanImage.path(key)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, PLAN_IMAGE)
    key
  end
end
