require 'test_helper'

class GroupAllocatorTest < ActiveSupport::TestCase
  SEED = 12_345

  # ------------------------------------------------------------------------
  # Named examples
  # ------------------------------------------------------------------------

  def test_everyone_gets_their_first_choice_when_there_is_room
    _, result = allocate([student(1, preferred: [10]), student(2, preferred: [20])], [group(10), group(20)])

    assert_equal({ 1 => 10, 2 => 20 }, result.assignments)
    assert_equal({ 1 => 1, 2 => 1 }, result.choices)
    assert_empty result.unplaced
  end

  def test_staff_priority_decides_who_gets_a_full_group
    # The games company: one place, three applicants, one is a games major
    students = [student(1, preferred: [10]), student(2, preferred: [10]), student(3, preferred: [10])]
    _, result = allocate(students, [group(10), group(20, capacity: 5)], priorities: { [10, 2] => 4 })

    assert_equal 10, result.assignments[2]
    assert_equal 20, result.assignments[1]
    assert_equal 20, result.assignments[3]
  end

  def test_higher_strength_beats_lower_strength
    students = [student(1, preferred: [10]), student(2, preferred: [10])]
    _, result = allocate(students, [group(10), group(20, capacity: 5)], priorities: { [10, 1] => 1, [10, 2] => 2 })

    assert_equal 10, result.assignments[2]
  end

  def test_priority_beats_the_lottery
    lucky, unlucky = by_lottery([1, 2])
    students = [student(1, preferred: [10]), student(2, preferred: [10])]
    _, result = allocate(students, [group(10), group(20, capacity: 5)], priorities: { [10, unlucky] => 1 })

    assert_equal 10, result.assignments[unlucky]
    assert_equal 20, result.assignments[lucky]
  end

  def test_ties_go_to_the_lower_lottery_number
    lucky, unlucky = by_lottery([1, 2])
    students = [student(1, preferred: [10]), student(2, preferred: [10])]
    _, result = allocate(students, [group(10), group(20, capacity: 5)])

    assert_equal 10, result.assignments[lucky]
    assert_equal 20, result.assignments[unlucky]
  end

  def test_ranking_a_group_higher_does_not_win_a_tie
    # b has the better lottery number but lists group 30 third. a lists it first.
    # Students 3 and 4 have staff priority for b's first two choices.
    b, a = by_lottery([1, 2])
    students = [
      student(a, preferred: [30]),
      student(b, preferred: [10, 20, 30]),
      student(3, preferred: [10]),
      student(4, preferred: [20])
    ]
    groups = [group(10), group(20), group(30), group(40, capacity: 5)]
    _, result = allocate(students, groups, priorities: { [10, 3] => 4, [20, 4] => 4 })

    assert_equal 30, result.assignments[b]
    assert_equal 3, result.choices[b]
    assert_equal 40, result.assignments[a]
    assert_equal :unlisted, result.choices[a]
  end

  def test_listing_a_group_beats_not_mentioning_it
    # Student 2 lists nothing, so whatever the lottery says, student 1 keeps group 10
    [1, 2, 3, 4, 5].each do |seed|
      _, result = allocate([student(1, preferred: [10]), student(2)], [group(10), group(20)], seed: seed)

      assert_equal 10, result.assignments[1]
      assert_equal 20, result.assignments[2]
      assert_equal :unlisted, result.choices[2]
    end
  end

  def test_avoided_groups_are_only_used_when_nothing_else_has_space
    _, result = allocate([student(1, avoid: [10])], [group(10), group(20)])
    assert_equal 20, result.assignments[1]

    _, result = allocate([student(1, avoid: [10]), student(2, preferred: [20])], [group(10), group(20)])
    assert_equal 10, result.assignments[1]
    assert_equal :avoided, result.choices[1]
  end

  def test_reports_students_who_cannot_be_placed
    _, result = allocate([student(1), student(2), student(3)], [group(10, capacity: 2)])

    assert_equal 2, result.assignments.size
    assert_equal 1, result.unplaced.size
  end

  def test_unlimited_groups_take_everyone
    students = (1..20).map { |id| student(id, preferred: [10]) }
    _, result = allocate(students, [group(10, capacity: nil)])

    assert_equal 20, result.assignments.values.count(10)
  end

  def test_existing_members_use_up_places
    _, result = allocate([student(1, preferred: [10])], [group(10, capacity: 2, members: 2), group(20)])

    assert_equal 20, result.assignments[1]
  end

  def test_locked_groups_take_no_one
    _, result = allocate([student(1, preferred: [10])], [group(10, locked: true), group(20)])

    assert_equal 20, result.assignments[1]
  end

  def test_tutorial_restriction
    students = [student(1, preferred: [10], tutorials: [2])]
    _, result = allocate(students, [group(10, tutorial: 1), group(20, tutorial: 2)], restrict: true)

    assert_equal 20, result.assignments[1]
  end

  def test_students_who_list_nothing_stay_in_their_own_tutorial_when_they_can
    # Allowed in tutorials 1 and 2, but currently enrolled in 2
    [1, 2, 3, 4, 5].each do |seed|
      students = [student(1, tutorials: [1, 2], current: [2])]
      _, result = allocate(students, [group(10, tutorial: 1), group(20, tutorial: 2)], seed: seed, restrict: true)

      assert_equal 20, result.assignments[1]
    end
  end

  # ------------------------------------------------------------------------
  # Meeting slots
  # ------------------------------------------------------------------------

  def test_students_get_their_preferred_time_within_a_group
    groups = [group(10, capacity: nil, slots: [slot(100, time: 'Mon 10'), slot(101, time: 'Tue 14')])]
    _, result = allocate([student(1, preferred: [10], times: ['Tue 14'])], groups)

    assert_equal 10, result.assignments[1]
    assert_equal 101, result.slots[1]
    assert_equal({ 1 => 1 }, result.time_choices)
  end

  def test_the_group_matters_more_than_the_time
    groups = [
      group(10, slots: [slot(100, time: 'Mon 9')]),
      group(20, slots: [slot(200, time: 'Tue 14')])
    ]
    _, result = allocate([student(1, preferred: [10, 20], times: ['Tue 14'], avoid_times: ['Mon 9'])], groups)

    assert_equal 10, result.assignments[1]
    assert_equal 100, result.slots[1]
    assert_equal :avoided, result.time_choices[1]
  end

  def test_a_full_slot_sends_students_to_the_groups_other_slot
    lucky, unlucky = by_lottery([1, 2])
    groups = [group(10, capacity: nil, slots: [slot(100, time: 'Mon 10'), slot(101, time: 'Tue 14')])]
    students = [student(1, preferred: [10], times: ['Mon 10']), student(2, preferred: [10], times: ['Mon 10'])]
    _, result = allocate(students, groups)

    assert_equal 100, result.slots[lucky]
    assert_equal 101, result.slots[unlucky]
  end

  def test_the_group_limit_applies_across_its_slots
    groups = [
      group(10, capacity: 2, slots: [slot(100, time: 'Mon 10', capacity: 2), slot(101, time: 'Tue 14', capacity: 2)]),
      group(20, capacity: 5)
    ]
    students = [1, 2, 3].map { |id| student(id, preferred: [10]) }
    _, result = allocate(students, groups)

    assert_equal 2, result.assignments.values.count(10)
  end

  def test_students_only_get_slots_they_can_attend
    groups = [
      group(10, capacity: nil, slots: [slot(100, time: 'Mon 10', campus: 2), slot(101, time: 'Tue 14', campus: 1)]),
      group(20, capacity: nil, slots: [slot(200, time: 'Mon 10', campus: 2)])
    ]
    _, result = allocate([student(1, preferred: [20, 10], campus: 1, times: ['Mon 10'])], groups)

    assert_equal 10, result.assignments[1]
    assert_equal 101, result.slots[1]
  end

  def test_slots_without_a_campus_take_anyone
    groups = [group(10, slots: [slot(100, time: 'Mon 10', campus: nil)])]
    _, result = allocate([student(1, preferred: [10], campus: 3)], groups)

    assert_equal 100, result.slots[1]
  end

  def test_groups_without_slots_take_no_one
    _, result = allocate([student(1, preferred: [10])], [group(10, slots: []), group(20, slots: [slot(200, time: 'Mon 10')])])

    assert_equal 20, result.assignments[1]
  end

  def test_existing_members_use_up_slot_places
    groups = [group(10, capacity: nil, slots: [slot(100, time: 'Mon 10', members: 1), slot(101, time: 'Tue 14')])]
    _, result = allocate([student(1, preferred: [10], times: ['Mon 10'])], groups)

    assert_equal 101, result.slots[1]
  end

  # ------------------------------------------------------------------------
  # The lottery
  # ------------------------------------------------------------------------

  def test_lottery_number_does_not_depend_on_other_students
    small = GroupAllocator.new(students: [student(5)], groups: [], seed: SEED)
    large = GroupAllocator.new(students: (1..50).map { |id| student(id) }, groups: [], seed: SEED)

    assert_equal small.lottery_number(5), large.lottery_number(5)
  end

  def test_lottery_is_fair_over_many_seeds
    wins = Hash.new(0)
    1000.times do |seed|
      _, result = allocate([student(1, preferred: [10]), student(2, preferred: [10])], [group(10)], seed: seed)
      wins[result.assignments.key(10)] += 1
    end

    assert_includes 400..600, wins[1]
  end

  def test_different_seeds_can_give_different_results
    students = [student(1, preferred: [10]), student(2, preferred: [10])]
    winners = (1..20).map { |seed| allocate(students, [group(10)], seed: seed).last.assignments.key(10) }

    assert_equal [1, 2], winners.uniq.sort
  end

  # ------------------------------------------------------------------------
  # Rules that must hold for every input
  # ------------------------------------------------------------------------

  def test_rules_hold_for_random_inputs
    rng = Random.new(2024)

    300.times do |seed|
      students, groups, priorities, restrict = random_case(rng)
      allocator, result = allocate(students, groups, seed: seed, priorities: priorities, restrict: restrict)

      assert_valid_result(allocator, result, students, groups, restrict)

      _, again = allocate(students, groups, seed: seed, priorities: priorities, restrict: restrict)
      assert_equal result, again, 'The same seed should give the same result'
    end
  end

  def test_rules_hold_for_random_inputs_with_meeting_slots
    rng = Random.new(2025)

    300.times do |seed|
      students, groups, priorities = random_slot_case(rng)
      allocator, result = allocate(students, groups, seed: seed, priorities: priorities)

      assert_valid_result(allocator, result, students, groups, false)

      _, again = allocate(students, groups, seed: seed, priorities: priorities)
      assert_equal result, again, 'The same seed should give the same result'
    end
  end

  private

  def student(id, preferred: [], avoid: [], tutorials: [1], current: tutorials, campus: 1, times: [], avoid_times: [])
    GroupAllocator::StudentInput.new(
      id: id,
      tutorial_ids: tutorials,
      preferred: preferred,
      avoid: avoid,
      current_tutorial_ids: current,
      campus_id: campus,
      preferred_times: times,
      avoid_times: avoid_times
    )
  end

  def group(id, capacity: 1, members: 0, tutorial: 1, locked: false, slots: nil)
    GroupAllocator::GroupInput.new(id: id, tutorial_id: tutorial, capacity: capacity, member_count: members, locked: locked, slots: slots)
  end

  def slot(id, time:, campus: 1, capacity: 1, members: 0)
    GroupAllocator::SlotInput.new(id: id, time: time, campus_id: campus, capacity: capacity, member_count: members)
  end

  def allocate(students, groups, seed: SEED, priorities: {}, restrict: false)
    allocator = GroupAllocator.new(
      students: students,
      groups: groups,
      seed: seed,
      priorities: priorities,
      restrict_to_tutorial: restrict
    )
    [allocator, allocator.call]
  end

  # Student ids ordered best lottery number first
  def by_lottery(ids, seed: SEED)
    allocator = GroupAllocator.new(students: [], groups: [], seed: seed)
    ids.sort_by { |id| allocator.lottery_number(id) }
  end

  def random_case(rng)
    groups = (1..rng.rand(1..6)).map do |id|
      group(
        id,
        capacity: rng.rand < 0.2 ? nil : rng.rand(1..4),
        members: rng.rand(0..1),
        tutorial: rng.rand(1..2),
        locked: rng.rand < 0.1
      )
    end
    group_ids = groups.map(&:id)

    students = (101..(100 + rng.rand(1..15))).map do |id|
      shuffled = group_ids.shuffle(random: rng)
      preferred = shuffled.take(rng.rand(0..[3, shuffled.size].min))
      avoid = (shuffled - preferred).take(rng.rand(0..1))
      student(id, preferred: preferred, avoid: avoid, tutorials: [rng.rand(1..2)])
    end

    priorities = {}
    students.each do |s|
      groups.each { |g| priorities[[g.id, s.id]] = [1, 2, 4].sample(random: rng) if rng.rand < 0.2 }
    end

    [students, groups, priorities, rng.rand < 0.5]
  end

  def random_slot_case(rng)
    times = ['Mon 10', 'Tue 14', 'Wed 9']
    groups = (1..rng.rand(1..5)).map do |id|
      slots = (1..rng.rand(0..3)).map do |k|
        slot(
          (id * 10) + k,
          time: times.sample(random: rng),
          campus: [nil, 1, 2].sample(random: rng),
          capacity: rng.rand < 0.2 ? nil : rng.rand(1..3),
          members: rng.rand(0..1)
        )
      end
      group(id, capacity: rng.rand < 0.3 ? nil : rng.rand(1..5), members: rng.rand(0..1), locked: rng.rand < 0.1, slots: slots)
    end
    group_ids = groups.map(&:id)

    students = (101..(100 + rng.rand(1..15))).map do |id|
      shuffled = group_ids.shuffle(random: rng)
      preferred = shuffled.take(rng.rand(0..[3, shuffled.size].min))
      ranked_times = times.shuffle(random: rng)
      liked = ranked_times.take(rng.rand(0..2))
      student(
        id,
        preferred: preferred,
        avoid: (shuffled - preferred).take(rng.rand(0..1)),
        campus: [1, 2].sample(random: rng),
        times: liked,
        avoid_times: (ranked_times - liked).take(rng.rand(0..1))
      )
    end

    priorities = {}
    students.each do |s|
      groups.each { |g| priorities[[g.id, s.id]] = [1, 2, 4].sample(random: rng) if rng.rand < 0.2 }
    end

    [students, groups, priorities]
  end

  # Would the group keep this student at this slot, if it chose from the pairs it
  # holds (without the student's own pair) plus this one? Groups keep pairs in rank
  # order while they have room overall and in the pair's slot.
  def group_would_take?(allocator, group, held_pairs, student_id, slot_id)
    group_left = allocator.free_places(group)
    slot_left = Hash.new { |left, id| left[id] = allocator.slot_free_places(allocator.slot(id)) }
    pairs = held_pairs.reject { |sid, _| sid == student_id } + [[student_id, slot_id]]

    pairs.sort_by { |sid, _| allocator.group_rank(group.id, sid) }.each do |sid, tid|
      next unless group_left.positive? && (tid.nil? || slot_left[tid].positive?)
      return true if sid == student_id

      group_left -= 1
      slot_left[tid] -= 1 unless tid.nil?
    end
    false
  end

  def assert_valid_result(allocator, result, students, groups, restrict)
    groups_by_id = groups.index_by(&:id)
    students_by_id = students.index_by(&:id)

    # Every student is placed once or reported as unplaced
    assert_equal students.map(&:id).sort, (result.assignments.keys + result.unplaced).sort

    held = Hash.new { |hash, key| hash[key] = [] }
    result.assignments.each { |student_id, group_id| held[group_id] << [student_id, result.slots[student_id]] }

    held.each do |group_id, pairs|
      g = groups_by_id.fetch(group_id)
      assert_not g.locked, "Locked group #{group_id} took new members"
      assert g.capacity.nil? || g.member_count + pairs.size <= g.capacity, "Group #{group_id} is over capacity"

      pairs.each do |student_id, slot_id|
        s = students_by_id.fetch(student_id)
        assert_includes s.tutorial_ids, g.tutorial_id, "Student #{student_id} is outside the group's tutorial" if restrict

        if g.slots.nil?
          assert_nil slot_id, "Student #{student_id} got a slot in a group without slots"
          next
        end

        slot = g.slots.find { |candidate| candidate.id == slot_id }
        assert slot, "Student #{student_id} is not in one of group #{group_id}'s slots"
        assert slot.campus_id.nil? || s.campus_id.nil? || slot.campus_id == s.campus_id, "Student #{student_id} cannot attend slot #{slot_id}"
      end

      next if g.slots.nil?

      pairs.group_by(&:last).each do |slot_id, in_slot|
        slot = allocator.slot(slot_id)
        assert slot.capacity.nil? || slot.member_count + in_slot.size <= slot.capacity, "Slot #{slot_id} is over capacity"
      end
    end

    # No student wants a place whose group would take them
    students.each do |s|
      order = allocator.order_for(s)
      current = result.assignments.key?(s.id) ? [result.assignments[s.id], result.slots[s.id]] : nil
      better = current ? order.take(order.index(current)) : order

      better.each do |group_id, slot_id|
        assert_not group_would_take?(allocator, groups_by_id.fetch(group_id), held[group_id], s.id, slot_id),
                   "Student #{s.id} wanted group #{group_id} slot #{slot_id.inspect}, which would take them"
      end
    end
  end
end
