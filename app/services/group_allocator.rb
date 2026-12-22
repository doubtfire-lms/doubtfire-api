require 'digest'

#
# Places students into groups for a preferential group set.
#
# Students apply to places in their own order. A place is a group, or, when the
# group set has meeting slots, a group at one of its meeting slots. Groups come in
# the student's order: preferred groups by rank, then the groups they did not
# mention, then the groups they asked to avoid. Within a group, its slots come in
# the student's time order. Each group keeps the applicants it ranks best and
# turns the rest away, and turned-away students move on to their next place.
# This is student-proposing deferred acceptance, so nobody is left wanting a
# place that would have taken them.
#
# A group ranks its applicants by:
#   1. interest   - listed the group, did not mention it, asked to avoid it
#   2. priority   - sum of the staff priority rules the student matches
#   3. lottery    - a number worked out from the seed and the student
#
# A group ranks a student the same whichever of its slots they apply for.
#
# This class only works on plain data, so it can be tested without the database.
#
class GroupAllocator
  # tutorial_ids: tutorials the student may be placed in (used when restricted to tutorials)
  # current_tutorial_ids: tutorials the student is enrolled in now. Groups they did
  # not mention are tried in these tutorials first, so nobody moves without asking.
  # campus_id: the student's campus, for meeting slots. nil means any campus.
  # preferred_times: meeting times, first choice first. avoid_times: times to avoid.
  # A time is any value that is equal for slots that meet at the same time.
  StudentInput = Struct.new(:id, :tutorial_ids, :preferred, :avoid, :current_tutorial_ids,
                            :campus_id, :preferred_times, :avoid_times, keyword_init: true)

  # capacity nil means unlimited. member_count is students already in the group.
  # slots nil means the group set has no meeting slots; [] means this group has none.
  GroupInput = Struct.new(:id, :tutorial_id, :capacity, :member_count, :locked, :slots, keyword_init: true)

  # A meeting slot. campus_id nil means students from any campus can attend.
  # capacity nil means unlimited. member_count is the group's members already in the slot.
  SlotInput = Struct.new(:id, :time, :campus_id, :capacity, :member_count, keyword_init: true)

  # assignments:  { student_id => group_id }
  # slots:        { student_id => slot_id }, for groups with meeting slots
  # unplaced:     [student_id, ...]
  # choices:      { student_id => 1, 2, ... | :unlisted | :avoided } for the group
  # time_choices: { student_id => 1, 2, ... | :unlisted | :avoided } for the slot's time
  Result = Struct.new(:assignments, :slots, :unplaced, :choices, :time_choices, keyword_init: true)

  attr_reader :students, :groups, :seed

  # priorities: { [group_id, student_id] => score }. Missing pairs score 0.
  def initialize(students:, groups:, seed:, priorities: {}, restrict_to_tutorial: false)
    @students = students
    @students_by_id = students.index_by(&:id)
    @groups = groups
    @groups_by_id = groups.index_by(&:id)
    @slots_by_id = groups.flat_map { |group| group.slots || [] }.index_by(&:id)
    @seed = seed
    @priorities = priorities
    @restrict_to_tutorial = restrict_to_tutorial
    @lottery_numbers = {}
  end

  def call
    queues = students.to_h { |student| [student.id, order_for(student)] }
    held = Hash.new { |hash, group_id| hash[group_id] = [] }
    waiting = students.map(&:id)

    until waiting.empty?
      student_id = waiting.shift
      group_id, slot_id = queues.fetch(student_id).shift
      next if group_id.nil? # nowhere left to apply, so they are unplaced

      applicants = held[group_id] + [[student_id, slot_id]]
      held[group_id], turned_away = choose(group(group_id), applicants)
      waiting.concat(turned_away.map(&:first))
    end

    build_result(held)
  end

  # The places a student applies to, in order. A place is [group_id, slot_id].
  def order_for(student)
    group_order_for(student).flat_map do |group_id|
      wanted = group(group_id)
      next [[group_id, nil]] if wanted.slots.nil?

      slot_order_for(student, wanted).map { |slot_id| [group_id, slot_id] }
    end
  end

  # The order a student wants groups in, leaving out groups that cannot take them.
  def group_order_for(student)
    eligible = groups.select { |group| eligible?(student, group) }.map(&:id)
    preferred = student.preferred.select { |id| eligible.include?(id) }
    avoided = student.avoid.select { |id| eligible.include?(id) } - preferred
    unlisted = eligible - preferred - avoided
    preferred + seeded_order(unlisted, student) + seeded_order(avoided, student)
  end

  # The group's slots this student can attend, in the student's time order:
  # preferred times by rank, then times they did not mention, then avoided times.
  def slot_order_for(student, group)
    group.slots.select { |slot| attendable?(student, slot) }.sort_by do |slot|
      [time_interest(student, slot.time), time_rank(student, slot.time), hash_number(seed, student.id, group.id, slot.id)]
    end.map(&:id)
  end

  # How a group ranks a student. Smaller is better; compare with <=>.
  def group_rank(group_id, student_id)
    [interest(group_id, student_id), -priority(group_id, student_id), lottery_number(student_id)]
  end

  # 0 when the student listed the group, 1 when they did not mention it, 2 when they avoided it.
  def interest(group_id, student_id)
    student = @students_by_id.fetch(student_id)
    return 0 if student.preferred.include?(group_id)
    return 2 if student.avoid.include?(group_id)

    1
  end

  def priority(group_id, student_id)
    @priorities.fetch([group_id, student_id], 0)
  end

  # Depends only on the seed and the student, so adding or removing other
  # students never changes it.
  def lottery_number(student_id)
    @lottery_numbers[student_id] ||= hash_number(seed, student_id)
  end

  def free_places(group)
    return Float::INFINITY if group.capacity.nil?

    [group.capacity - group.member_count, 0].max
  end

  def slot_free_places(slot)
    return Float::INFINITY if slot.capacity.nil?

    [slot.capacity - slot.member_count, 0].max
  end

  def group(group_id)
    @groups_by_id.fetch(group_id)
  end

  def slot(slot_id)
    @slots_by_id.fetch(slot_id)
  end

  private

  # Splits a group's applicants, as [student_id, slot_id] pairs, into those it
  # keeps and those it turns away. It goes from the best ranked down, keeping each
  # one while the group and their slot both have a place left.
  def choose(group, applicants)
    places = free_places(group)
    slot_places = Hash.new { |hash, slot_id| hash[slot_id] = slot_free_places(slot(slot_id)) }

    applicants.sort_by { |student_id, _| group_rank(group.id, student_id) }.partition do |_, slot_id|
      next false unless places.positive? && (slot_id.nil? || slot_places[slot_id].positive?)

      places -= 1
      slot_places[slot_id] -= 1 unless slot_id.nil?
      true
    end
  end

  def eligible?(student, group)
    return false if group.locked
    return false if free_places(group).zero?
    return false if @restrict_to_tutorial && !student.tutorial_ids.include?(group.tutorial_id)

    group.slots.nil? || group.slots.any? { |slot| attendable?(student, slot) }
  end

  def attendable?(student, slot)
    return false if slot_free_places(slot).zero?

    slot.campus_id.nil? || student.campus_id.nil? || slot.campus_id == student.campus_id
  end

  # 0 for a preferred time, 1 for a time not mentioned, 2 for an avoided time
  def time_interest(student, time)
    return 0 if Array(student.preferred_times).include?(time)
    return 2 if Array(student.avoid_times).include?(time)

    1
  end

  def time_rank(student, time)
    Array(student.preferred_times).index(time) || 0
  end

  # Groups in the student's current tutorials first, then a seeded shuffle
  def seeded_order(group_ids, student)
    current = student.current_tutorial_ids || []
    group_ids.sort_by do |group_id|
      in_current_tutorial = current.include?(group(group_id).tutorial_id)
      [in_current_tutorial ? 0 : 1, hash_number(seed, student.id, group_id)]
    end
  end

  def hash_number(*parts)
    Digest::SHA256.hexdigest(parts.join(':')).to_i(16)
  end

  # held: { group_id => [[student_id, slot_id], ...] }
  def build_result(held)
    assignments = {}
    slots = {}
    held.each do |group_id, pairs|
      pairs.each do |student_id, slot_id|
        assignments[student_id] = group_id
        slots[student_id] = slot_id unless slot_id.nil?
      end
    end

    Result.new(
      assignments: assignments,
      slots: slots,
      unplaced: students.map(&:id) - assignments.keys,
      choices: assignments.to_h { |student_id, group_id| [student_id, choice_for(@students_by_id.fetch(student_id), group_id)] },
      time_choices: slots.to_h { |student_id, slot_id| [student_id, time_choice_for(@students_by_id.fetch(student_id), slot(slot_id).time)] }
    )
  end

  def choice_for(student, group_id)
    index = student.preferred.index(group_id)
    return index + 1 if index

    student.avoid.include?(group_id) ? :avoided : :unlisted
  end

  def time_choice_for(student, time)
    index = Array(student.preferred_times).index(time)
    return index + 1 if index

    Array(student.avoid_times).include?(time) ? :avoided : :unlisted
  end
end
