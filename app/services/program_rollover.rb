class ProgramRollover
  def self.destination!(child, period_id, start_date)
    candidates = child.program.program_definition.programs.where.not(id: child.program_id)
    matches = if period_id
                candidates.where(teaching_period_id: period_id)
              else
                candidates.where(teaching_period_id: nil, start_date: start_date.all_day)
              end
    offerings = matches.limit(2).to_a
    return offerings.first if offerings.one?

    child.errors.add(:base, 'Roll over the Program first. Choose a semester with one matching Program offering.')
    raise ActiveRecord::RecordInvalid, child
  end

  def initialize(previous, current)
    @previous = previous
    @current = current
  end

  # Only previously inherited tasks can reuse a definition in the new
  # offering. Ordinary local tasks still go through the usual uniqueness checks.
  def inherited_task!(previous)
    task = @current.task_definitions.find_by(abbreviation: previous.abbreviation)
    unless task&.inherited_from_program?
      previous.reject_program_change!("Cannot find Program task #{previous.abbreviation} in the new offering. Check its abbreviation.")
    end
    if previous.tutorial_stream
      stream = @current.tutorial_streams.find_by!(abbreviation: previous.tutorial_stream.abbreviation)
      task.update!(tutorial_stream: stream)
    end
    task
  end

  # Unit#rollover has already copied the streams, sets and task definitions.
  # Copy Program configuration only. New student enrolments restore choices.
  def copy_groups!
    @previous.unit_roles.find_each { |role| copy_role(role) }
    tutorials = @previous.tutorials.index_by(&:id).transform_values do |tutorial|
      copy = tutorial.dup
      copy.unit = @current
      copy.tutorial_stream = @current.tutorial_streams.find_by!(abbreviation: tutorial.tutorial_stream.abbreviation) if tutorial.tutorial_stream
      copy.unit_role = copy_role(tutorial.unit_role)
      copy.save!
      copy
    end

    @previous.group_sets.each do |set|
      new_set = @current.group_sets.find_by!(name: set.name)
      groups = set.groups.index_by(&:id).transform_values do |group|
        copy = group.dup
        copy.group_set = new_set
        copy.tutorial = tutorials.fetch(group.tutorial_id)
        copy.save!
        copy
      end
      set.program_group_rule&.rollover!(new_set, groups)
    end
  end

  private

  def copy_role(role)
    return unless role

    @current.unit_roles.find_or_create_by!(user: role.user) do |copy|
      copy.role = role.role
      copy.observer_only = role.observer_only
    end
  end
end
