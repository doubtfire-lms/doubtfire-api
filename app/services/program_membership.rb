# Group submissions remain scoped to the local group. Capacity is shared by
# the copies of the same Program group and counts people, not enrolments.
class ProgramMembership
  def self.members(source_id)
    copies = ProgramSyncLink.where(record_type: 'Group', source_id: source_id).select(:copy_id)
    GroupMembership.joins(:project).where(group_id: copies, active: true, projects: { enrolled: true })
  end

  def self.counts(unit)
    sources = if unit.program_id?
                unit.program_sync_links.where(record_type: 'Group').pluck(:copy_id, :source_id).to_h
              else
                unit.groups.ids.index_with(&:itself)
              end
    counts = ProgramSyncLink.joins('INNER JOIN group_memberships gm ON gm.group_id = program_sync_links.copy_id')
                            .joins('INNER JOIN projects p ON p.id = gm.project_id')
                            .where(record_type: 'Group', source_id: sources.values)
                            .where('gm.active = ? AND p.enrolled = ?', true, true)
                            .group(:source_id).distinct.count('p.user_id')
    sources.transform_values { |source_id| counts.fetch(source_id, 0) }
  end

  # Include new students waiting to choose and returners whose previous
  # company is full, gone or in a different tutorial.
  def self.unassigned_counts(set)
    copies = ProgramSyncLink.for_source(set)
    assigned = GroupMembership.joins(:group).where(active: true, groups: { group_set_id: copies.select(:copy_id) })
    Project.where(enrolled: true, unit_id: copies.select(:unit_id))
           .where.not(id: assigned.select(:project_id)).group(:unit_id).count
  end

  def self.count(group)
    members(ProgramSyncLink.group_source_id(group)).distinct.count('projects.user_id')
  end

  def self.reserve!(membership)
    link = ProgramSyncLink.for_copy(membership.group)
    return unless link

    # Competing imports and joins in different Units must lock the same row.
    source = Group.lock.find(link.source_id)
    return unless source.capacity

    users = members(source.id).where.not(projects: { user_id: membership.project.user_id })
    return if users.lock.pluck('projects.user_id').uniq.size < source.capacity

    membership.errors.add(:group, 'is full across the Program.')
    raise ActiveRecord::RecordInvalid, membership
  end

  def self.restore!(project)
    return unless project.enrolled? && project.unit.program_id?

    program = project.unit.program
    ProgramGroupRule.where(group_set_id: program.group_sets.select(:id)).find_each do |rule|
      new(program, rule, project.user).restore!(project)
    end
  end

  def self.record!(membership)
    link = ProgramSyncLink.for_copy(membership.group)
    return unless link

    group = Group.find(link.source_id)
    rule = group.group_set.program_group_rule
    return unless rule

    new(link.program, rule, membership.project.user).record!(membership, group)
  end

  def initialize(program, rule, user)
    @program = program
    @rule = rule
    @user = user
  end

  def apply!(project)
    set = child_copy(project.unit, @rule.group_set)
    membership = project.group_membership_for_groupset(set) if set
    return restore!(project) unless membership&.active?

    source = Group.find(ProgramSyncLink.group_source_id(membership.group))
    record!(membership, source)
  end

  def restore!(project)
    set = child_copy(project.unit, @rule.group_set)
    return if !set || project.group_for_groupset(set)

    previous = ProgramGroupAssignment.latest(@program, @user, @rule.set_key)
    source = @rule.destination(previous, @program)
    return unless source

    group = child_copy(project.unit, source)
    return unless group
    return if set.keep_groups_in_same_class && !project.enrolled_in?(group.tutorial)

    # A full company must not prevent enrolment in the teaching Unit.
    GroupMembership.transaction(requires_new: true) do
      Group.lock.find(source.id)
      existing = self.class.members(source.id).exists?(projects: { user_id: @user.id })
      next if !existing && group.at_capacity?

      group.add_member(project)
    end
  end

  def record!(membership, group)
    choice = ProgramGroupAssignment.find_or_initialize_by(program: @program, user: @user, set_key: @rule.set_key)
    choice.update!(program_definition_id: @program.program_definition_id,
                   group_key: membership.active? ? @rule.group_keys.fetch(group.id.to_s) : nil)
    ProgramSyncContext.set(assigning_groups: true) do
      @user.projects.where(unit_id: @program.child_units.select(:id), enrolled: true)
           .where.not(id: membership.project_id).find_each do |other|
        destination = child_copy(other.unit, group)
        next unless destination

        if membership.active?
          next if destination.group_set.keep_groups_in_same_class && !other.enrolled_in?(destination.tutorial)

          destination.add_member(other)
        elsif other.group_for_groupset(destination.group_set) == destination
          destination.remove_member(other)
        end
      end
    end
  end

  private

  def child_copy(unit, source)
    link = ProgramSyncLink.for_source(source).find_by(unit: unit)
    source.class.find(link.copy_id) if link
  end
end
