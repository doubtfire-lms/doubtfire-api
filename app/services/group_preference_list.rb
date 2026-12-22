#
# Reads and replaces one student's preference list for a preferential group set.
#
#   list = GroupPreferenceList.new(group_set, project)
#   list.replace(preferred: [12, 7, 9], avoid: [4]) # => true, or false with list.errors
#
# For a group set with meeting slots the student can also rank meeting times,
# each a [day, time] pair:
#
#   list.replace(preferred: [12], avoid: [], preferred_times: [%w[Monday 10:00]], avoid_times: [])
#
# The rank of a preferred group or time is its position in the array, so the
# client never sends rank numbers. Saving at least one preferred group completes
# any Group Preference task linked to the group set.
#
class GroupPreferenceList
  attr_reader :group_set, :project, :errors

  def initialize(group_set, project)
    @group_set = group_set
    @project = project
    @errors = []
  end

  def preferred_ids
    rows.preferred.order(:rank).pluck(:group_id)
  end

  def avoid_ids
    rows.avoid.order(:group_id).pluck(:group_id)
  end

  def preferred_times
    time_rows.preferred.order(:rank).map(&:time)
  end

  def avoid_times
    time_rows.avoid.order(:meeting_day, :meeting_time).map(&:time)
  end

  # Leave preferred_times and avoid_times out to keep the saved times.
  def replace(preferred:, avoid:, preferred_times: nil, avoid_times: nil)
    preferred = Array(preferred).map(&:to_i)
    avoid = Array(avoid).map(&:to_i)
    times_given = !(preferred_times.nil? && avoid_times.nil?)
    preferred_times = clean_times(preferred_times)
    avoid_times = clean_times(avoid_times)

    @errors = check(preferred, avoid)
    @errors += check_times(preferred_times, avoid_times) if times_given
    return false if errors.any?

    GroupPreference.transaction do
      rows.delete_all
      preferred.each_with_index do |group_id, index|
        rows.create!(group_id: group_id, kind: :preferred, rank: index + 1)
      end
      avoid.each do |group_id|
        rows.create!(group_id: group_id, kind: :avoid, rank: nil)
      end
      save_times(preferred_times, avoid_times) if times_given
    end

    complete_preference_tasks if preferred.any?
    true
  end

  private

  def rows
    group_set.group_preferences.where(project: project)
  end

  def time_rows
    group_set.meeting_time_preferences.where(project: project)
  end

  def clean_times(times)
    Array(times).map { |day, time| [day.to_s, time.to_s] }
  end

  def check_times(preferred_times, avoid_times)
    listed = preferred_times + avoid_times
    return [] if listed.empty?
    return ['This group set does not have meeting times'] unless group_set.meeting_slots?

    problems = []
    problems << 'Each meeting time can only be listed once' if listed.uniq.length != listed.length

    offered = group_set.meeting_times_for(project)
    problems << 'You can only choose meeting times offered at your campus' unless listed.all? { |time| offered.include?(time) }
    problems
  end

  def save_times(preferred_times, avoid_times)
    time_rows.delete_all
    preferred_times.each_with_index do |(day, time), index|
      time_rows.create!(meeting_day: day, meeting_time: time, kind: :preferred, rank: index + 1)
    end
    avoid_times.each do |day, time|
      time_rows.create!(meeting_day: day, meeting_time: time, kind: :avoid, rank: nil)
    end
  end

  def check(preferred, avoid)
    problems = []
    problems << 'This group set does not use preferences' unless group_set.preferential?
    problems << 'Preferences are not open for you right now' unless group_set.preferences_open_for?(project)
    problems << 'Only students enrolled in this unit can set preferences' unless project.enrolled && project.unit_id == group_set.unit_id

    if group_set.max_preferences.present? && preferred.length > group_set.max_preferences
      problems << "You can prefer at most #{group_set.max_preferences} groups"
    end
    problems << "You can avoid at most #{group_set.max_avoids} groups" if avoid.length > group_set.max_avoids

    listed = preferred + avoid
    problems << 'Each group can only be listed once' if listed.uniq.length != listed.length

    groups = group_set.groups.where(id: listed.uniq).to_a
    problems << 'Groups must belong to this group set' if groups.length != listed.uniq.length

    allowed = group_set.allowed_tutorial_ids_for(project)
    if allowed && !groups.all? { |group| allowed.include?(group.tutorial_id) }
      problems << 'You can only choose groups in your own tutorial'
    end

    problems
  end

  # Marks the student's Group Preference tasks complete, acting as the unit's main convenor
  def complete_preference_tasks
    actor = project.unit.main_convenor_user
    return if actor.nil?

    group_set.preference_task_definitions.each do |task_definition|
      task = project.task_for_task_definition(task_definition)
      next if task.task_status == TaskStatus.complete

      task.trigger_transition(trigger: 'complete', by_user: actor, system_transition: true)
    end
  end
end
