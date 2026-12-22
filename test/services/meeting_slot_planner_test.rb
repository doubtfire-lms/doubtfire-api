require 'test_helper'

class MeetingSlotPlannerTest < ActiveSupport::TestCase
  # ------------------------------------------------------------------------
  # Named examples
  # ------------------------------------------------------------------------

  def test_a_group_gets_enough_slots_for_its_students
    plan = plan_for([group(1, max: 3, students: students(12))], slots_at(%w[Mon Tue Wed Thu], capacity: 5))

    assert_equal 3, plan[1].size
  end

  def test_a_group_never_gets_more_than_its_maximum
    plan = plan_for([group(1, max: 1, students: students(12))], slots_at(%w[Mon Tue Wed], capacity: 5))

    assert_equal 1, plan[1].size
  end

  def test_each_slot_goes_to_one_group
    groups = [group(1, max: 2, students: students(8)), group(2, max: 2, students: students(8))]
    plan = plan_for(groups, slots_at(%w[Mon Tue Wed Thu], capacity: 4))

    assert_equal 2, plan[1].size
    assert_equal 2, plan[2].size
    assert_empty plan[1] & plan[2]
  end

  def test_a_slot_two_groups_want_goes_to_one_of_them
    plan = plan_for([group(1, students: students(3)), group(2, students: students(3))], [slot(10, time: 'Mon')])

    assert_equal [10], plan.values.flatten
  end

  def test_unavailable_slots_are_never_given
    plan = plan_for([group(1, unavailable: [10], students: students(3, times: ['Mon']))], [slot(10, time: 'Mon'), slot(11, time: 'Tue')])

    assert_equal [11], plan[1]
  end

  def test_a_group_gets_its_slots_at_different_times
    # Two rooms on Monday and one on Tuesday. The group needs two slots.
    slots = [slot(10, time: 'Mon', capacity: 3), slot(11, time: 'Mon', capacity: 3), slot(12, time: 'Tue', capacity: 3)]
    plan = plan_for([group(1, max: 2, students: students(6, times: ['Mon']))], slots)

    assert_equal 2, plan[1].size
    assert_includes plan[1], 12
  end

  def test_slots_are_at_the_students_campus
    plan = plan_for([group(1, students: students(3, campus: 2))], [slot(10, time: 'Mon', campus: 1), slot(11, time: 'Mon', campus: 2)])

    assert_equal [11], plan[1]
  end

  def test_students_at_two_campuses_get_a_slot_at_each
    students = students(2, campus: 1) + students(2, campus: 2)
    plan = plan_for([group(1, max: 2, students: students)], [slot(10, time: 'Mon', campus: 1), slot(11, time: 'Mon', campus: 2)])

    assert_equal [10, 11], plan[1].sort
  end

  def test_slots_without_a_campus_suit_anyone
    plan = plan_for([group(1, students: students(3, campus: 2))], [slot(10, time: 'Mon', campus: nil)])

    assert_equal [10], plan[1]
  end

  def test_slots_go_to_the_times_students_prefer
    plan = plan_for([group(1, students: students(3, times: ['Tue']))], [slot(10, time: 'Mon'), slot(11, time: 'Tue')])

    assert_equal [11], plan[1]
  end

  def test_avoided_times_are_used_last
    plan = plan_for([group(1, students: students(3, avoid: ['Mon']))], [slot(10, time: 'Mon'), slot(11, time: 'Tue')])

    assert_equal [11], plan[1]
  end

  def test_current_slots_are_kept_and_count_towards_the_maximum
    plan = plan_for([group(1, max: 1, current: [10], students: students(9, times: ['Tue']))], [slot(10, time: 'Mon'), slot(11, time: 'Tue')])

    assert_equal [10], plan[1]
  end

  def test_current_slots_are_not_given_to_other_groups
    groups = [group(1, current: [10], students: students(1)), group(2, students: students(3, times: ['Mon']))]
    plan = plan_for(groups, [slot(10, time: 'Mon'), slot(11, time: 'Tue')])

    assert_equal [10], plan[1]
    assert_equal [11], plan[2]
  end

  def test_groups_without_students_get_no_new_slots
    plan = plan_for([group(1, students: [])], [slot(10, time: 'Mon')])

    assert_equal [], plan[1]
  end

  # ------------------------------------------------------------------------
  # When there are not enough slots
  # ------------------------------------------------------------------------

  def test_every_group_gets_a_slot_before_any_gets_a_second
    # Group 1 likes every time, so giving it two slots would cost the least
    times = %w[Mon Tue Wed]
    groups = [group(1, max: 2, students: students(6, times: times)), group(2, max: 2, students: students(6)), group(3, max: 2, students: students(6))]
    plan = plan_for(groups, slots_at(times, capacity: 3))

    assert_equal [1, 1, 1], plan.values.map(&:size)
  end

  def test_a_group_that_already_has_a_slot_waits_for_groups_without_one
    groups = [group(1, max: 2, current: [10], students: students(6, times: ['Tue'])), group(2, students: students(3))]
    plan = plan_for(groups, [slot(10, time: 'Mon', capacity: 3), slot(11, time: 'Tue', capacity: 3)])

    assert_equal({ 1 => [10], 2 => [11] }, plan)
  end

  def test_the_last_slot_goes_to_the_group_with_more_students
    plan = plan_for([group(1, students: students(1)), group(2, students: students(5))], [slot(10, time: 'Mon')])

    assert_equal({ 1 => [], 2 => [10] }, plan)
  end

  def test_a_group_allowed_one_slot_meets_where_most_of_its_students_are
    students = students(4, campus: 1) + students(1, campus: 2)
    plan = plan_for([group(1, max: 1, students: students)], [slot(10, time: 'Mon', campus: 1), slot(11, time: 'Mon', campus: 2)])

    assert_equal [10], plan[1]
  end

  # ------------------------------------------------------------------------
  # Rules that must hold for every input
  # ------------------------------------------------------------------------

  def test_rules_hold_for_random_inputs
    rng = Random.new(2026)

    300.times do
      groups, slots = random_case(rng)
      planner = MeetingSlotPlanner.new(groups: groups, slots: slots)
      plan = planner.call

      assert_valid_plan(planner, plan, groups, slots)
      assert_equal plan, MeetingSlotPlanner.new(groups: groups, slots: slots).call, 'The same input should give the same plan'
    end
  end

  private

  def group(id, max: 1, current: [], unavailable: [], students: [])
    MeetingSlotPlanner::GroupInput.new(id: id, max_slots: max, current_slot_ids: current, unavailable_slot_ids: unavailable, students: students)
  end

  def students(count, campus: 1, times: [], avoid: [])
    Array.new(count) { MeetingSlotPlanner::StudentInput.new(campus_id: campus, preferred_times: times, avoid_times: avoid) }
  end

  def slot(id, time:, campus: 1, capacity: 6)
    MeetingSlotPlanner::SlotInput.new(id: id, time: time, campus_id: campus, capacity: capacity)
  end

  def slots_at(times, capacity:)
    times.each_with_index.map { |time, index| slot(10 + index, time: time, capacity: capacity) }
  end

  def plan_for(groups, slots)
    MeetingSlotPlanner.new(groups: groups, slots: slots).call
  end

  def random_case(rng)
    times = %w[Mon Tue Wed]
    slots = (1..rng.rand(0..8)).map do |id|
      slot(id, time: times.sample(random: rng), campus: [nil, 1, 2].sample(random: rng), capacity: rng.rand < 0.2 ? nil : rng.rand(1..4))
    end
    slot_ids = slots.map(&:id).shuffle(random: rng)

    groups = (1..rng.rand(1..4)).map do |id|
      current = slot_ids.shift(rng.rand < 0.3 ? 1 : 0)
      unavailable = slots.map(&:id).sample(rng.rand(0..2), random: rng) - current
      people = (1..rng.rand(0..8)).map do
        liked = times.shuffle(random: rng)
        MeetingSlotPlanner::StudentInput.new(
          campus_id: [nil, 1, 2].sample(random: rng),
          preferred_times: liked.take(rng.rand(0..2)),
          avoid_times: liked.drop(2).take(rng.rand(0..1))
        )
      end
      group(id, max: rng.rand(1..3), current: current, unavailable: unavailable, students: people)
    end

    [groups, slots]
  end

  def assert_valid_plan(planner, plan, groups, slots)
    slots_by_id = slots.index_by(&:id)
    assert_equal groups.map(&:id).sort, plan.keys.sort, 'Every group should be in the plan'

    given = plan.values.flatten
    assert_equal given.uniq, given, 'A slot was given to more than one group'

    groups.each do |g|
      ids = plan.fetch(g.id)
      new_ids = ids - g.current_slot_ids

      assert_equal g.current_slot_ids.sort, (ids & g.current_slot_ids).sort, "Group #{g.id} lost a slot it had"
      assert_operator ids.size, :<=, [g.max_slots, g.current_slot_ids.size].max, "Group #{g.id} has too many slots"
      assert_operator new_ids.size, :<=, planner.slots_needed(g).values.sum, "Group #{g.id} got slots it does not need"
      assert_empty new_ids & g.unavailable_slot_ids, "Group #{g.id} got a slot it cannot use"
      ids.each { |id| assert slots_by_id.key?(id), "Slot #{id} does not exist" }

      meeting_times = ids.map { |id| [slots_by_id.fetch(id).campus_id, slots_by_id.fetch(id).time] }
      assert_equal meeting_times.uniq.size, meeting_times.size, "Group #{g.id} meets twice at the same time and campus"
    end
  end
end
