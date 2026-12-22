#
# Loads a preferential group set from the database, allocates students to its
# groups, and either returns the result (preview) or saves it (run!).
#
# Without meeting slots this is one GroupAllocator pass. With meeting slots it is
# three passes:
#   1. estimate  - GroupAllocator without slots, to see roughly who each group gets
#   2. plan      - MeetingSlotPlanner gives each group slots for those students
#   3. allocate  - GroupAllocator again, placing students into a group and one of its slots
#
# After the main allocation, place_late_students! places students who enrolled
# late, once their own preference window has closed, into the slots groups have.
#
class GroupAllocationRunner
  class AlreadyAllocated < StandardError; end
  class NotAllocated < StandardError; end
  class NotPreferential < StandardError; end

  # result: the GroupAllocator::Result. projects: { project_id => project }.
  # slot_plan: { group_id => [tutorial_id, ...] }, each group's meeting slots.
  Outcome = Struct.new(:result, :projects, :slot_plan, keyword_init: true)

  attr_reader :group_set

  def initialize(group_set)
    @group_set = group_set
  end

  def preview
    # Work from what is in the database now, not a group set object whose groups may be cached
    @group_set = GroupSet.find(group_set.id)
    summary(allocate(unplaced_projects, plan_slots: true))
  end

  def run!
    GroupSet.transaction do
      # Lock the row so two runs at once cannot both allocate
      @group_set = GroupSet.lock.find(group_set.id)
      raise AlreadyAllocated, "#{group_set.name} has already been allocated" if group_set.allocated?

      outcome = allocate(unplaced_projects, plan_slots: true)
      save_slot_plan(outcome.slot_plan)
      failed = save(outcome)
      group_set.update!(allocated_at: Time.zone.now)
      summary(outcome, failed)
    end
  end

  def place_late_students!(now = Time.zone.now)
    GroupSet.transaction do
      @group_set = GroupSet.lock.find(group_set.id)
      raise NotAllocated, "#{group_set.name} has not been allocated yet" unless group_set.allocated?

      late = never_placed_projects.select { |project| group_set.late_preferences_due_at(project) <= now }
      outcome = allocate(late, plan_slots: false)
      failed = save(outcome)
      summary(outcome, failed)
    end
  end

  private

  def active_projects
    group_set.unit.active_projects.includes(:user, :tutorial_enrolments)
  end

  # Enrolled students not currently in a group in this set
  def unplaced_projects
    placed = memberships.where(active: true).pluck(:project_id)
    active_projects.where.not(id: placed).to_a
  end

  # Enrolled students who have never been in a group in this set. Students staff
  # removed from a group keep an inactive membership, so they are not put back.
  def never_placed_projects
    active_projects.where.not(id: memberships.pluck(:project_id)).to_a
  end

  def memberships
    GroupMembership.joins(:group).where(groups: { group_set_id: group_set.id })
  end

  # plan_slots: give groups new meeting slots first. Late placement only uses the
  # slots groups already have.
  def allocate(projects, plan_slots:)
    raise NotPreferential, "#{group_set.name} does not use preferences" unless group_set.preferential?

    projects = projects.index_by(&:id)
    groups = group_set.groups.includes(:group_meeting_slots, :group_unavailable_slots).to_a
    tutorials = group_set.unit.tutorials.to_a
    students = student_inputs(projects.values, tutorials)
    priorities = priorities(groups, projects.values)

    slot_plan = groups.to_h { |group| [group.id, group.group_meeting_slots.map(&:tutorial_id)] }
    if group_set.meeting_slots? && plan_slots
      estimate = allocator(students, groups.map { |group| group_input(group, capacity: estimated_capacity(group)) }, priorities).call
      slot_plan = MeetingSlotPlanner.new(groups: planner_groups(groups, estimate, students, tutorials), slots: planner_slots).call
    end

    group_inputs = groups.map do |group|
      group_input(group, slot_ids: group_set.meeting_slots? ? slot_plan.fetch(group.id, []) : nil)
    end

    Outcome.new(result: allocator(students, group_inputs, priorities).call, projects: projects, slot_plan: slot_plan)
  end

  def allocator(students, group_inputs, priorities)
    GroupAllocator.new(
      students: students,
      groups: group_inputs,
      seed: group_set.allocation_seed,
      priorities: priorities,
      restrict_to_tutorial: group_set.keep_groups_in_same_class
    )
  end

  # Gives groups the new meeting slots in the plan
  def save_slot_plan(slot_plan)
    return unless group_set.meeting_slots?

    group_set.groups.includes(:group_meeting_slots).find_each do |group|
      new_slots = slot_plan.fetch(group.id, []) - group.group_meeting_slots.map(&:tutorial_id)
      new_slots.each { |tutorial_id| group.group_meeting_slots.create!(tutorial_id: tutorial_id) }
    end
  end

  # Adds each student to their group, moving them into the group's tutorial when
  # the set keeps groups in one class, and into their meeting slot when it has
  # meeting slots. Returns the students who could not be placed.
  def save(outcome)
    groups = group_set.groups.includes(:tutorial).index_by(&:id)
    slots = meeting_tutorials.index_by(&:id)
    failed = []

    outcome.result.assignments.each do |project_id, group_id|
      project = outcome.projects.fetch(project_id)
      group = groups.fetch(group_id)
      meeting_slot = slots[outcome.result.slots[project_id]]

      Project.transaction(requires_new: true) do
        project.enrol_in(group.tutorial) if moves_tutorial?(project, group)
        project.enrol_in(meeting_slot) if meeting_slot
        group.add_member(project)
      end
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotDestroyed => e
      failed << { project_id: project_id, username: project.student.username, error: e.message }
    end

    failed
  end

  def moves_tutorial?(project, group)
    group_set.keep_groups_in_same_class && !project.tutorial_enrolments.map(&:tutorial_id).include?(group.tutorial_id)
  end

  def student_inputs(projects, tutorials)
    project_ids = projects.map(&:id)
    group_preferences = group_set.group_preferences.where(project_id: project_ids).group_by(&:project_id)
    time_preferences = group_set.meeting_time_preferences.where(project_id: project_ids).group_by(&:project_id)

    projects.map do |project|
      student_input(project, group_preferences.fetch(project.id, []), time_preferences.fetch(project.id, []), tutorials)
    end
  end

  def student_input(project, preferences, time_preferences, tutorials)
    current = project.tutorial_enrolments.map(&:tutorial_id)

    GroupAllocator::StudentInput.new(
      id: project.id,
      tutorial_ids: group_set.allowed_tutorial_ids_for(project, tutorials) || current,
      preferred: preferences.select(&:preferred?).sort_by(&:rank).map(&:group_id),
      avoid: preferences.select(&:avoid?).map(&:group_id),
      current_tutorial_ids: current,
      campus_id: project.campus_id,
      preferred_times: time_preferences.select(&:preferred?).sort_by(&:rank).map(&:time),
      avoid_times: time_preferences.select(&:avoid?).map(&:time)
    )
  end

  # slot_ids nil means the set has no meeting slots
  def group_input(group, capacity: group.capacity, slot_ids: nil)
    GroupAllocator::GroupInput.new(
      id: group.id,
      tutorial_id: group.tutorial_id,
      capacity: capacity,
      member_count: group.student_count,
      locked: group.locked,
      slots: slot_ids&.map { |tutorial_id| slot_input(tutorial_id) }
    )
  end

  def slot_input(tutorial_id)
    tutorial = meeting_tutorials_by_id.fetch(tutorial_id)

    GroupAllocator::SlotInput.new(
      id: tutorial.id,
      time: [tutorial.meeting_day, tutorial.meeting_time],
      campus_id: tutorial.campus_id,
      capacity: slot_capacity(tutorial),
      # Everyone enrolled takes a seat in the room, in the group or not
      member_count: TutorialEnrolment.where(tutorial_id: tutorial.id).count
    )
  end

  def member_ids(group)
    @member_ids ||= {}
    @member_ids[group.id] ||= group.projects.pluck(:id)
  end

  # Tutorials have a capacity of -1 when they have no limit
  def slot_capacity(tutorial)
    tutorial.capacity.nil? || tutorial.capacity.negative? ? nil : tutorial.capacity
  end

  def meeting_tutorials
    @meeting_tutorials ||= group_set.meeting_slots.to_a
  end

  def meeting_tutorials_by_id
    @meeting_tutorials_by_id ||= meeting_tutorials.index_by(&:id)
  end

  # For the estimate pass: roughly how many students a group's slots could hold
  def estimated_capacity(group)
    sizes = meeting_tutorials.map { |tutorial| slot_capacity(tutorial) }.compact.sort
    return group.capacity if sizes.empty?

    by_slots = group.max_meeting_slots * sizes[sizes.size / 2]
    group.capacity.nil? ? by_slots : [group.capacity, by_slots].min
  end

  # Each group's expected students for the planner: its current members plus the
  # students the estimate pass gave it
  def planner_groups(groups, estimate, students, tutorials)
    expected = estimate.assignments.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |(student_id, group_id), result|
      result[group_id] << student_id
    end
    students_by_id = students.index_by(&:id)
    members = member_inputs(groups, tutorials)

    groups.map do |group|
      people = expected[group.id].map { |student_id| students_by_id.fetch(student_id) } + members.fetch(group.id, [])

      MeetingSlotPlanner::GroupInput.new(
        id: group.id,
        max_slots: group.max_meeting_slots,
        current_slot_ids: group.group_meeting_slots.map(&:tutorial_id),
        unavailable_slot_ids: group.group_unavailable_slots.map(&:tutorial_id),
        students: people.map do |student|
          MeetingSlotPlanner::StudentInput.new(campus_id: student.campus_id, preferred_times: student.preferred_times, avoid_times: student.avoid_times)
        end
      )
    end
  end

  # { group_id => [GroupAllocator::StudentInput] } for students already in each group
  def member_inputs(groups, tutorials)
    projects = Project.where(id: groups.flat_map { |group| member_ids(group) }).includes(:tutorial_enrolments).index_by(&:id)
    inputs = student_inputs(projects.values, tutorials).index_by(&:id)
    groups.to_h { |group| [group.id, member_ids(group).map { |id| inputs.fetch(id) }] }
  end

  def planner_slots
    meeting_tutorials.map do |tutorial|
      MeetingSlotPlanner::SlotInput.new(
        id: tutorial.id,
        time: [tutorial.meeting_day, tutorial.meeting_time],
        campus_id: tutorial.campus_id,
        capacity: slot_capacity(tutorial)
      )
    end
  end

  # { [group_id, project_id] => total weight of matching rules }
  def priorities(groups, projects)
    rules = GroupPriorityRule.where(group_id: groups.map(&:id)).to_a
    results = GroupPriorityRule.results_lookup(rules, projects)

    scores = Hash.new(0)
    rules.each do |rule|
      projects.each do |project|
        scores[[rule.group_id, project.id]] += rule.weight if rule.matches?(project, results)
      end
    end
    scores
  end

  def summary(outcome, failed = [])
    result = outcome.result
    groups = group_set.groups.index_by(&:id)

    assignments = result.assignments.map do |project_id, group_id|
      project = outcome.projects.fetch(project_id)
      {
        project_id: project_id,
        username: project.student.username,
        group_id: group_id,
        choice: result.choices[project_id],
        moves_tutorial: moves_tutorial?(project, groups.fetch(group_id)),
        meeting_tutorial_id: result.slots[project_id],
        time_choice: result.time_choices[project_id]
      }
    end

    unplaced = result.unplaced.map do |project_id|
      { project_id: project_id, username: outcome.projects.fetch(project_id).student.username }
    end

    {
      assignments: assignments,
      unplaced: unplaced,
      failed: failed,
      meeting_slots: group_set.meeting_slots? ? outcome.slot_plan : nil,
      placed_count: result.assignments.size - failed.size,
      first_choice_count: result.choices.values.count(1)
    }
  end
end
