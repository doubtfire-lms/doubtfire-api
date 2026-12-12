require 'test_helper'

class RoomLayoutsApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  SVG = <<~SVG.freeze
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="-5 -5 10 10">
      <style>.outline { fill: none; stroke: blue }</style>
      <rect class="outline" x="-5" y="-5" width="10" height="10"/>
    </svg>
  SVG
  PNG = Base64.strict_decode64('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP1sAAAAASUVORK5CYII=').freeze

  setup do
    @campus = FactoryBot.create(:campus)
    @buildings_path = "/api/campuses/#{@campus.id}/buildings"
    add_auth_header_for(user: FactoryBot.create(:user, :admin))
  end

  def app
    Rails.application
  end

  def test_location_admin_scope_and_signed_level_order
    post_json @buildings_path, { code: '94', full_name: 'Alan Finkel Building', address_line1: '94 Innovation Walk' }
    assert_equal 201, last_response.status, last_response.body
    building_id = last_response_body.fetch('id')
    path = "#{@buildings_path}/#{building_id}"

    post_json "#{path}/floors", { code: 'G02', display_name: 'Ground', level: 0 }
    assert_equal 201, last_response.status, last_response.body
    post_json "#{path}/floors", { code: 'LG', display_name: 'Basement', level: -2 }
    assert_equal 201, last_response.status, last_response.body
    get path
    assert_equal [-2, 0], last_response_body.fetch('floors').pluck('level')

    other_campus = FactoryBot.create(:campus)
    get "/api/campuses/#{other_campus.id}/buildings/#{building_id}"
    assert_equal 404, last_response.status

    add_auth_header_for(user: FactoryBot.create(:user, :student))
    get @buildings_path
    assert_equal 403, last_response.status
  end

  def test_floor_removal_requires_room_removal_and_deletes_plan_layers
    floor = create_floor
    floor_path = "#{@buildings_path}/#{floor.building_id}/floors/#{floor.id}"

    Dir.mktmpdir do |storage|
      FileHelper.stub(:student_work_dir, storage) do
        post "#{floor_path}/layers", { name: 'Floor plan', image: svg_upload }
        assert_equal 201, last_response.status, last_response.body
        layer_id = last_response_body.fetch('id')
        room_path = create_room(floor_path, '101')

        delete floor_path
        assert_equal 409, last_response.status
        assert FloorPlanLayer.exists?(layer_id)

        delete room_path
        assert_equal 204, last_response.status
        delete floor_path
        assert_equal 204, last_response.status, last_response.body
        assert_not BuildingFloor.exists?(floor.id)
        assert_not FloorPlanLayer.exists?(layer_id)
      end
    end
  end

  def test_shared_layers_keep_their_bytes_and_support_independent_room_masks_and_tables
    floor = create_floor
    floor_path = "#{@buildings_path}/#{floor.building_id}/floors/#{floor.id}"

    Dir.mktmpdir do |storage|
      FileHelper.stub(:student_work_dir, storage) do
        post "#{floor_path}/layers", { name: 'Floor plan', image: svg_upload }
        assert_equal 201, last_response.status, last_response.body
        layer_id = last_response_body.fetch('id')
        put_json "#{floor_path}/layers/#{layer_id}", { name: 'Plan', rotation: 270, scale: 1.25, offset_x: -0.1, offset_y: 0.2, opacity: 0.75 }
        assert_equal 200, last_response.status, last_response.body
        assert_equal [270, 1.25, -0.1, 0.2, 0.75], last_response_body.values_at('rotation', 'scale', 'offset_x', 'offset_y', 'opacity')

        get "#{floor_path}/layers/#{layer_id}/image"
        assert_equal 200, last_response.status
        assert_equal 'image/svg+xml', last_response.content_type
        assert_equal 'attachment', last_response.headers.fetch('Content-Disposition')
        assert_equal SVG, last_response.body

        first_room = create_room(floor_path, '101')
        second_room = create_room(floor_path, '102')
        first = save_layout(first_room, source: 'floor', rotation: -90, scale: 1.25, mask_points: mask(0.1), tables: [{ label: '1', x: 0.2, y: 0.2 }])
        second = save_layout(second_room, source: 'floor', mask_points: mask(0.5), tables: [{ label: '1', x: 0.6, y: 0.2 }])
        assert_equal [0, 1.0], second.values_at('rotation', 'scale')
        get first_room
        assert_equal [-90, 1.25], last_response_body.fetch('layout').values_at('rotation', 'scale')
        assert_equal 270, floor.floor_plan_layers.find(layer_id).rotation
        assert_not_equal first.fetch('mask_points'), second.fetch('mask_points')
        assert_not_equal first.fetch('tables').first.fetch('id'), second.fetch('tables').first.fetch('id')
        assert_equal 1, Dir.glob("#{storage}/floor-plans/*").length
        assert_empty Dir.glob("#{storage}/room-layouts/*")

        delete "#{floor_path}/layers/#{layer_id}"
        assert_equal 409, last_response.status
      end
    end
  end

  def test_floor_layer_image_revalidates_only_for_authorised_requests
    floor = create_floor
    layers_path = "#{@buildings_path}/#{floor.building_id}/floors/#{floor.id}/layers"

    Dir.mktmpdir do |storage|
      FileHelper.stub(:student_work_dir, storage) do
        post layers_path, { name: 'Floor plan', image: svg_upload }
        assert_equal 201, last_response.status, last_response.body
        image_path = "#{layers_path}/#{last_response_body.fetch('id')}/image"

        get image_path
        assert_equal 200, last_response.status
        assert_equal 'private, no-cache', last_response.headers.fetch('Cache-Control')
        assert_includes last_response.headers.fetch('Vary').downcase, 'auth-token'
        assert_includes last_response.headers.fetch('Vary').downcase, 'username'
        etag = last_response.headers.fetch('ETag')

        get image_path, {}, { 'HTTP_IF_NONE_MATCH' => etag }
        assert_equal 304, last_response.status
        assert_empty last_response.body

        add_auth_header_for(user: FactoryBot.create(:user, :student))
        get image_path, {}, { 'HTTP_IF_NONE_MATCH' => etag }
        assert_equal 403, last_response.status
      end
    end
  end

  def test_standalone_svg_uses_same_table_coordinates_and_protects_against_stale_edits
    floor = create_floor
    path = "#{@buildings_path}/#{floor.building_id}/floors/#{floor.id}"
    room_path = create_room(path, '101')

    Dir.mktmpdir do |storage|
      FileHelper.stub(:student_work_dir, storage) do
        initial_tables = [
          { label: '1', x: 0.2, y: 0.3 }, { label: '2', x: 0.4, y: 0.5 }
        ]
        first = save_layout(room_path, image: svg_upload, source: 'image', rotation: 90, scale: 0.8, tables: initial_tables)
        tables = first.fetch('tables')
        revision = first.slice('id', 'lock_version')
        change = revision.merge(source: 'image', tables: [tables[0].merge('label' => '2'), tables[1].merge('label' => '1')])
        updated = save_layout(room_path, **change)
        assert_equal [90, 0.8], updated.values_at('rotation', 'scale')
        assert_equal %w[2 1], updated.fetch('tables').pluck('label')
        assert_equal tables.pluck('id'), updated.fetch('tables').pluck('id')
        assert_operator updated.fetch('lock_version'), :>, first.fetch('lock_version')

        put "#{room_path}/layout", { plan: change.to_json }
        assert_equal 409, last_response.status
        assert_equal 1, Dir.glob("#{storage}/room-layouts/*").length

        get room_path
        assert_equal updated, last_response_body.fetch('layout')

        png = Rack::Test::UploadedFile.new(StringIO.new(PNG), 'image/png', original_filename: 'room.png')
        save_layout(room_path, image: png, **updated.slice('id', 'lock_version', 'source', 'tables'))
        get "#{room_path}/layout/image"
        assert_equal 'image/png', last_response.content_type
        assert_equal 'private, no-store', last_response.headers.fetch('Cache-Control')
        assert_equal PNG, last_response.body.b
        assert_equal 1, Dir.glob("#{storage}/room-layouts/*").length
      end
    end
  end

  def test_shared_floor_plan_saves_tables_without_a_room_outline
    floor = create_floor
    path = "#{@buildings_path}/#{floor.building_id}/floors/#{floor.id}"

    Dir.mktmpdir do |storage|
      FileHelper.stub(:student_work_dir, storage) do
        post "#{path}/layers", { name: 'Floor plan', image: svg_upload }
        assert_equal 201, last_response.status, last_response.body
        room_path = create_room(path, '101')

        layout = save_layout(room_path, source: 'floor', mask_points: [], tables: [{ label: '1', x: 0.2, y: 0.3 }])
        assert_empty layout.fetch('mask_points')
        assert_equal ['1', 0.2, 0.3], layout.fetch('tables').first.values_at('label', 'x', 'y')

        get path
        assert_equal false, last_response_body.fetch('rooms').first.fetch('has_room_image')

        change = layout.slice('id', 'lock_version', 'source', 'tables')
        change['mask_points'] = [{ x: 0.2, y: 0.3 }]
        put "#{room_path}/layout", { plan: change.to_json }
        assert_equal 400, last_response.status

        get room_path
        assert_equal layout, last_response_body.fetch('layout')
      end
    end
  end

  def test_switching_saved_sources_keeps_both_plans_and_their_own_tables
    floor = create_floor
    path = "#{@buildings_path}/#{floor.building_id}/floors/#{floor.id}"

    Dir.mktmpdir do |storage|
      FileHelper.stub(:student_work_dir, storage) do
        post "#{path}/layers", { name: 'Floor plan', image: svg_upload }
        assert_equal 201, last_response.status, last_response.body
        room_path = create_room(path, '101')
        shared = save_layout(room_path, source: 'floor', mask_points: mask(0.1), tables: [{ label: '1', x: 0.2, y: 0.2 }])
        uploaded = save_layout(room_path, source: 'image', image: svg_upload, tables: [{ label: '2', x: 0.6, y: 0.4 }])

        get room_path
        assert_equal uploaded, last_response_body.fetch('layout')
        layouts = last_response_body.fetch('layouts').sort_by { |layout| layout.fetch('id') }
        assert_equal [shared, uploaded], layouts

        get path
        assert_equal 200, last_response.status, last_response.body
        assert_equal shared.fetch('mask_points'), last_response_body.fetch('rooms').first.fetch('floor_outline')
        assert_equal true, last_response_body.fetch('rooms').first.fetch('has_room_image')

        selected = save_layout(room_path, **shared.slice('id', 'lock_version', 'source', 'tables', 'mask_points'))
        get room_path
        assert_equal selected, last_response_body.fetch('layout')
        image_layout = last_response_body.fetch('layouts').find { |layout| layout.fetch('source') == 'image' }
        assert_equal uploaded, image_layout
        get "#{room_path}/layout/image"
        assert_equal SVG, last_response.body

        delete "#{room_path}/layout", selected.slice('id', 'lock_version')
        assert_equal 204, last_response.status, last_response.body
        get room_path
        assert_equal uploaded, last_response_body.fetch('layout')
        assert_equal [uploaded], last_response_body.fetch('layouts')

        get path
        assert_equal 200, last_response.status, last_response.body
        assert_empty last_response_body.fetch('rooms').first.fetch('floor_outline')
        assert_equal true, last_response_body.fetch('rooms').first.fetch('has_room_image')

        delete "#{room_path}/layout", uploaded.slice('id', 'lock_version')
        assert_equal 204, last_response.status, last_response.body
        get path
        assert_equal false, last_response_body.fetch('rooms').first.fetch('has_room_image')
      end
    end
  end

  def test_room_names_are_optional_and_survive_code_only_updates
    floor = create_floor
    floor_path = "#{@buildings_path}/#{floor.building_id}/floors/#{floor.id}"

    post_json "#{floor_path}/rooms", { room_code: '101', name: '  Collaborative  ' }
    assert_equal 201, last_response.status, last_response.body
    room_path = "#{floor_path}/rooms/#{last_response_body.fetch('id')}"
    assert_equal 'Collaborative', last_response_body.fetch('name')

    put_json room_path, { room_code: '102' }
    assert_equal 200, last_response.status, last_response.body
    assert_equal %w[102 Collaborative], last_response_body.values_at('room_code', 'name')

    get floor_path
    assert_equal 'Collaborative', last_response_body.fetch('rooms').first.fetch('name')

    put_json room_path, { room_code: '102', name: nil }
    assert_equal 200, last_response.status, last_response.body
    assert_nil last_response_body.fetch('name')
  end

  def test_room_status_can_be_toggled_without_changing_the_plan
    floor = create_floor
    room = floor.rooms.create!(room_code: '101', name: 'Collaborative')
    layout = room.room_layouts.create!(source: 'floor', created_by: FactoryBot.create(:user, :admin))
    room.update!(active_room_layout: layout)
    outline = mask(0.1)
    outline.each_with_index { |point, position| layout.room_mask_points.create!(**point, position: position) }
    table = layout.room_tables.create!(label: '1', x: 0.2, y: 0.2)
    floor_path = "#{@buildings_path}/#{floor.building_id}/floors/#{floor.id}"
    room_path = "#{floor_path}/rooms/#{room.id}"

    assert room.active?
    put_json room_path, { active: false }
    assert_equal 200, last_response.status, last_response.body
    assert_equal [false, '101', 'Collaborative'], last_response_body.values_at('active', 'room_code', 'name')

    get floor_path
    saved_room = last_response_body.fetch('rooms').first
    assert_equal false, saved_room.fetch('active')
    assert_equal outline.map(&:stringify_keys), saved_room.fetch('floor_outline')

    put_json room_path, { active: true }
    assert_equal 200, last_response.status, last_response.body
    assert last_response_body.fetch('active')
    assert_equal layout.id, room.reload.active_room_layout_id
    assert RoomTable.exists?(table.id)
  end

  def test_deleting_a_room_requires_reassigning_its_tutorials_first
    floor = create_floor
    room = floor.rooms.create!(room_code: '101')
    layout = room.room_layouts.create!(source: 'floor', created_by: FactoryBot.create(:user, :admin))
    table = layout.room_tables.create!(label: '1', x: 0.2, y: 0.3)
    tutorial = FactoryBot.create(:tutorial, campus: @campus, room: room)
    path = "#{@buildings_path}/#{floor.building_id}/floors/#{floor.id}/rooms/#{room.id}"

    delete path
    assert_equal 409, last_response.status, last_response.body
    assert_equal room.id, tutorial.reload.room_id
    assert RoomTable.exists?(table.id)

    tutorial.update!(room: nil)
    delete path
    assert_equal 204, last_response.status, last_response.body
    assert_not Room.exists?(room.id)
    assert_not RoomLayout.exists?(layout.id)
    assert_not RoomTable.exists?(table.id)
  end

  private

  def create_floor
    building = @campus.buildings.create!(code: '94', full_name: 'Alan Finkel Building')
    building.building_floors.create!(code: '01', display_name: 'Level 1', level: 1)
  end

  def create_room(floor_path, code)
    post_json "#{floor_path}/rooms", { room_code: code }
    assert_equal 201, last_response.status, last_response.body
    "#{floor_path}/rooms/#{last_response_body.fetch('id')}"
  end

  def save_layout(room_path, image: nil, **plan)
    header 'CONTENT_TYPE', nil
    payload = { plan: plan.to_json }
    payload[:image] = image if image
    put "#{room_path}/layout", payload
    assert_equal 200, last_response.status, last_response.body
    last_response_body
  end

  def mask(left)
    [{ x: left, y: 0.1 }, { x: left + 0.3, y: 0.1 }, { x: left, y: 0.4 }]
  end

  def svg_upload
    Rack::Test::UploadedFile.new(StringIO.new(SVG), 'image/svg+xml', original_filename: 'plan.svg')
  end
end
