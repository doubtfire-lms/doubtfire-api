#
# Decides which meeting slots each group gets, before students are placed in them.
#
# A first allocation pass, without slots, shows roughly which students each group
# will get. Each group then needs enough slots for those students at their
# campuses, up to its maximum, at the times they prefer. Each slot goes to at most
# one group and never to a group that marked it unavailable, and a group never
# gets two slots at the same time and campus. Slots a group already has stay.
#
# This class only works on plain data, so it can be tested without the database.
#
class MeetingSlotPlanner
  # max_slots: the most slots the group may have
  # current_slot_ids: slots the group already has (staff gave them); it keeps them
  # unavailable_slot_ids: slots the group must not get
  # students: the students expected in the group
  GroupInput = Struct.new(:id, :max_slots, :current_slot_ids, :unavailable_slot_ids, :students, keyword_init: true)

  # campus_id nil means the student can attend any campus. Times as in GroupAllocator.
  StudentInput = Struct.new(:campus_id, :preferred_times, :avoid_times, keyword_init: true)

  # campus_id nil means students from any campus can attend. capacity nil means unlimited.
  SlotInput = Struct.new(:id, :time, :campus_id, :capacity, keyword_init: true)

  UNLISTED_COST = 10 # a time a student did not mention
  AVOIDED_COST = 100 # a time a student asked to avoid
  NO_SLOT_COST = 200 # a student whose group has no slot they can attend

  attr_reader :groups, :slots

  def initialize(groups:, slots:)
    @groups = groups
    @slots = slots
    @slots_by_id = slots.index_by(&:id)
  end

  # Returns { group_id => [slot_id, ...] } for every group: its current slots plus any new ones.
  #
  # This is a minimum-cost flow, where each unit of flow is one new slot:
  #
  #   source -> group -> group's students at a campus -> campus and time -> slot -> sink
  #
  # The limits on the way are the group's allowance, the slots those students need,
  # one slot per group at each campus and time, and one group per slot. The flow
  # gives out as many slots as it can, at the times that cost least.
  def call
    @flow = MinCostFlow.new
    slot_edges = groups.to_h { |group| [group.id, add_group(group)] }
    free_slots.each { |slot| @flow.add_edge([:slot, slot.id], :sink, capacity: 1) }
    @flow.run(:source, :sink)

    groups.to_h do |group|
      new_slot_ids = slot_edges[group.id].select { |_, edge| edge.flow.positive? }.keys
      [group.id, group.current_slot_ids + new_slot_ids]
    end
  end

  # Slots no group has yet
  def free_slots
    @free_slots ||= slots.index_by(&:id).except(*groups.flat_map(&:current_slot_ids)).values
  end

  # How many more slots the group may get
  def allowance(group)
    [group.max_slots - group.current_slot_ids.size, 0].max
  end

  # { campus_id => new slots needed } for the group's students that its current
  # slots cannot already hold. campus_id nil is students who can attend any campus.
  def slots_needed(group)
    spare = group.current_slot_ids.index_with { |id| slot(id).capacity || Float::INFINITY }

    group.students.group_by(&:campus_id).each_with_object({}) do |(campus_id, students), needed|
      count = students.size
      group.current_slot_ids.each do |id|
        next unless attendable?(campus_id, slot(id))

        taken = [spare[id], count].min
        spare[id] -= taken
        count -= taken
      end
      next if count <= 0

      size = typical_capacity(usable_slots(group, campus_id))
      needed[campus_id] = size.nil? ? 1 : (count.to_f / size).ceil
    end
  end

  # Free slots the group could get that students from campus_id can attend
  def usable_slots(group, campus_id)
    free_slots.reject { |slot| group.unavailable_slot_ids.include?(slot.id) }
              .select { |slot| attendable?(campus_id, slot) }
  end

  # The [campus_id, time] pairs the group already meets at
  def current_times(group)
    group.current_slot_ids.map { |id| [slot(id).campus_id, slot(id).time] }
  end

  # How much the group's students from campus_id dislike meeting at this time.
  # Each student adds their rank minus one for a preferred time, UNLISTED_COST
  # for a time they did not mention and AVOIDED_COST for a time they avoid.
  def time_cost(group, campus_id, time)
    group.students.select { |student| student.campus_id == campus_id }.sum do |student|
      rank = Array(student.preferred_times).index(time)
      next rank if rank

      Array(student.avoid_times).include?(time) ? AVOIDED_COST : UNLISTED_COST
    end
  end

  def slot(slot_id)
    @slots_by_id.fetch(slot_id)
  end

  def attendable?(campus_id, slot)
    slot.campus_id.nil? || campus_id.nil? || slot.campus_id == campus_id
  end

  private

  # Adds a group's part of the network. Returns { slot_id => edge } for the slots
  # it could get; the edges with flow are the slots it does get.
  def add_group(group)
    @flow.add_edge(:source, [:group, group.id], capacity: allowance(group))

    slots_needed(group).each_with_object({}) do |(campus_id, needed), slot_edges|
      add_need(group, campus_id, needed)

      new_times(group, campus_id).each do |(slot_campus_id, time), slots_then|
        meeting = [group.id, slot_campus_id, time]
        @flow.add_edge([:need, group.id, campus_id], [:meeting, *meeting], capacity: 1, cost: time_cost(group, campus_id, time))
        next if slot_edges.key?(slots_then.first.id) # added for students at another campus

        # Going through one edge of capacity 1 stops the group meeting twice at once
        @flow.add_edge([:meeting, *meeting], [:room, *meeting], capacity: 1)
        slots_then.each { |slot| slot_edges[slot.id] = @flow.add_edge([:room, *meeting], [:slot, slot.id], capacity: 1) }
      end
    end
  end

  # The first slot these students can attend saves NO_SLOT_COST for each of them.
  # So when slots are short, everyone's first slot comes before anyone's second,
  # and the slots go where they help the most students.
  def add_need(group, campus_id, needed)
    path = [[:group, group.id], [:need, group.id, campus_id]]

    unless group.current_slot_ids.any? { |id| attendable?(campus_id, slot(id)) }
      students_here = group.students.count { |student| student.campus_id == campus_id }
      @flow.add_edge(*path, capacity: 1, cost: -NO_SLOT_COST * students_here)
      needed -= 1
    end
    @flow.add_edge(*path, capacity: needed)
  end

  # { [campus_id, time] => slots } the group could get for students from campus_id,
  # leaving out times it already meets at
  def new_times(group, campus_id)
    usable_slots(group, campus_id).group_by { |slot| [slot.campus_id, slot.time] }.except(*current_times(group))
  end

  # The middle capacity of these slots, or nil when any is unlimited or there are none
  def typical_capacity(candidates)
    sizes = candidates.map(&:capacity)
    return nil if sizes.empty? || sizes.any?(&:nil?)

    sizes.sort[sizes.size / 2]
  end
end
