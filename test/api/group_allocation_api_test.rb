require 'test_helper'

class GroupAllocationApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def setup
    @unit = FactoryBot.create(:unit, with_students: false)
    @tutorial = @unit.tutorials.first
    @group_set = FactoryBot.create(:group_set, unit: @unit, allocation_type: :preferential)
    @groups = FactoryBot.create_list(:group, 3, group_set: @group_set, tutorial: @tutorial)
    @project = @unit.enrol_student(FactoryBot.create(:user, :student), @tutorial.campus)
    @project.enrol_in(@tutorial)
  end

  def test_students_save_and_read_their_own_preferences
    add_auth_header_for user: @project.student

    put_json preferences_path, { preferred: [@groups[1].id, @groups[0].id], avoid: [@groups[2].id] }
    assert_equal 200, last_response.status, last_response_body

    get preferences_path
    assert_equal [@groups[1].id, @groups[0].id], last_response_body['preferred']
    assert_equal [@groups[2].id], last_response_body['avoid']
  end

  def test_invalid_lists_are_rejected
    add_auth_header_for user: @project.student

    put_json preferences_path, { preferred: [@groups[0].id], avoid: [@groups[0].id] }
    assert_equal 403, last_response.status
  end

  def test_staff_cannot_save_preferences_and_students_cannot_see_everyones
    add_auth_header_for user: @unit.main_convenor_user
    put_json preferences_path, { preferred: [@groups[0].id] }
    assert_equal 403, last_response.status

    add_auth_header_for user: @project.student
    get "#{preferences_path}/all"
    assert_equal 403, last_response.status
  end

  def test_only_convenors_add_rules_and_run_allocation
    rules_path = "/api/units/#{@unit.id}/group_sets/#{@group_set.id}/groups/#{@groups[0].id}/priority_rules"
    rule = { kind: 'student', strength: 'high', project_id: @project.id }

    add_auth_header_for user: @project.student
    post_json rules_path, rule
    assert_equal 403, last_response.status
    post_json allocation_path, {}
    assert_equal 403, last_response.status

    add_auth_header_for user: @unit.main_convenor_user
    post_json rules_path, rule
    assert_equal 201, last_response.status, last_response_body
    post_json allocation_path, {}
    assert_equal 201, last_response.status, last_response_body
    assert_not_nil @project.reload.group_for_groupset(@group_set)
  end

  def test_preview_does_not_save
    add_auth_header_for user: @unit.main_convenor_user

    post_json "#{allocation_path}/preview", {}
    assert_equal 201, last_response.status, last_response_body
    assert_nil @group_set.reload.allocated_at
  end

  def test_group_set_responses_hide_the_seed
    add_auth_header_for user: @unit.main_convenor_user

    put_json "/api/units/#{@unit.id}/group_sets/#{@group_set.id}", { group_set: { name: 'Project teams' } }
    assert_equal 'preferential', last_response_body['allocation_type']
    assert_not last_response_body.key?('allocation_seed')
  end

  def test_students_cannot_see_staff_priority_rules
    add_auth_header_for user: @project.student

    get "/api/units/#{@unit.id}/group_sets/#{@group_set.id}/groups/#{@groups[0].id}/priority_rules"
    assert_equal 403, last_response.status
  end

  def test_preferences_show_which_groups_a_student_can_choose
    @group_set.update!(keep_groups_in_same_class: true)
    FactoryBot.create(:group, group_set: @group_set, tutorial: FactoryBot.create(:tutorial, unit: @unit, campus: @tutorial.campus))
    add_auth_header_for user: @project.student

    get preferences_path
    assert_equal @groups.map(&:id).sort, last_response_body['eligible_group_ids'].sort
    assert last_response_body['open']
  end

  def test_staff_can_move_students_after_allocation
    add_auth_header_for user: @unit.main_convenor_user
    post_json allocation_path, {}
    from = @project.reload.group_for_groupset(@group_set)
    to = (@groups - [from]).first

    delete_json "/api/units/#{@unit.id}/group_sets/#{@group_set.id}/groups/#{from.id}/members/#{@project.id}"
    assert_equal 200, last_response.status, last_response_body
    post_json "/api/units/#{@unit.id}/group_sets/#{@group_set.id}/groups/#{to.id}/members/#{@project.id}", {}
    assert_equal 201, last_response.status, last_response_body
  end

  def test_staff_choose_the_meeting_stream_and_how_many_slots_a_group_can_have
    stream = FactoryBot.create(:tutorial_stream, unit: @unit)
    add_auth_header_for user: @unit.main_convenor_user

    put_json "/api/units/#{@unit.id}/group_sets/#{@group_set.id}", { group_set: { meeting_tutorial_stream_id: stream.id } }
    assert_equal stream.id, last_response_body['meeting_tutorial_stream_id'], last_response_body

    put_json group_path(@groups[0]), { group: { max_meeting_slots: 3 } }
    assert_equal 3, last_response_body['max_meeting_slots'], last_response_body
  end

  def test_staff_set_meeting_slots_and_slots_a_group_cannot_use
    monday, = meeting_slots
    add_auth_header_for user: @unit.main_convenor_user

    put_json "#{group_path(@groups[0])}/meeting_slots", { tutorial_ids: [monday.id] }
    assert_equal 200, last_response.status, last_response_body
    assert_equal [monday.id], last_response_body['meeting_tutorial_ids']

    put_json "#{group_path(@groups[1])}/unavailable_slots", { tutorial_ids: [monday.id] }
    assert_equal 200, last_response.status, last_response_body
    assert_equal [monday.id], last_response_body['unavailable_tutorial_ids']

    # A slot cannot go to a second group
    put_json "#{group_path(@groups[2])}/meeting_slots", { tutorial_ids: [monday.id] }
    assert_equal 403, last_response.status
    assert_empty @groups[2].group_meeting_slots
  end

  def test_students_cannot_set_meeting_slots
    monday, = meeting_slots
    add_auth_header_for user: @project.student

    put_json "#{group_path(@groups[0])}/meeting_slots", { tutorial_ids: [monday.id] }
    assert_equal 403, last_response.status
  end

  def test_students_rank_meeting_times
    meeting_slots
    add_auth_header_for user: @project.student

    put_json preferences_path, {
      preferred: [@groups[0].id],
      preferred_times: [{ day: 'Tuesday', time: '10:00' }],
      avoid_times: [{ day: 'Monday', time: '10:00' }]
    }
    assert_equal 200, last_response.status, last_response_body

    get preferences_path
    assert last_response_body['meeting_times']
    assert_equal [{ 'day' => 'Tuesday', 'time' => '10:00' }], last_response_body['preferred_times']
    assert_equal [{ 'day' => 'Monday', 'time' => '10:00' }], last_response_body['avoid_times']
    assert_equal 2, last_response_body['eligible_times'].size
  end

  def test_staff_see_students_who_listed_only_groups_or_only_times
    meeting_slots
    times_only = @unit.enrol_student(FactoryBot.create(:user, :student), @tutorial.campus)
    assert GroupPreferenceList.new(@group_set, @project).replace(preferred: [@groups[0].id], avoid: [])
    assert GroupPreferenceList.new(@group_set, times_only).replace(preferred: [], avoid: [], preferred_times: [%w[Tuesday 10:00]], avoid_times: [])

    add_auth_header_for user: @unit.main_convenor_user
    get "#{preferences_path}/all"

    assert_equal 200, last_response.status, last_response_body
    rows = last_response_body.index_by { |row| row['project_id'] }
    assert_equal [@project.id, times_only.id].sort, rows.keys.sort
    assert_equal [@groups[0].id], rows[@project.id]['preferred']
    assert_empty rows[@project.id]['preferred_times']
    assert_empty rows[times_only.id]['preferred']
    assert_equal [{ 'day' => 'Tuesday', 'time' => '10:00' }], rows[times_only.id]['preferred_times']
  end

  private

  def group_path(group)
    "/api/units/#{@unit.id}/group_sets/#{@group_set.id}/groups/#{group.id}"
  end

  # Monday and Tuesday slots in a new meeting stream for the group set
  def meeting_slots
    stream = FactoryBot.create(:tutorial_stream, unit: @unit)
    slots = %w[Monday Tuesday].map do |day|
      FactoryBot.create(:tutorial, unit: @unit, tutorial_stream: stream, campus: @tutorial.campus, meeting_day: day, meeting_time: '10:00', capacity: 3)
    end
    @group_set.update!(meeting_tutorial_stream: stream)
    slots
  end

  def preferences_path
    "/api/units/#{@unit.id}/group_sets/#{@group_set.id}/preferences"
  end

  def allocation_path
    "/api/units/#{@unit.id}/group_sets/#{@group_set.id}/allocation"
  end
end
