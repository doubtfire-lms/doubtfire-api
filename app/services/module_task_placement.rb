class ModuleTaskPlacement
  def self.default_settings(unit)
    target_date = unit.end_date&.to_date || 2.weeks.from_now.to_date
    {
      target_grade: unit.grade_values.first,
      weighting: 4,
      start_date: unit.start_date&.to_date || Date.current,
      target_date: target_date,
      due_date: target_date
    }
  end

  def self.add!(unit:, definition:, settings:, retry_existing: true)
    add_all!(unit: unit, definitions: [definition], settings: settings, retry_existing: retry_existing).first
  end

  def self.add_all!(unit:, definitions:, settings:, retry_existing: true)
    raise ArgumentError, 'A learning module cannot import tasks' if unit.learning_module?
    raise ArgumentError, 'Task must belong to a learning module' unless definitions.all?(&:module_source?)
    raise ArgumentError, 'Target grade is not enabled for this unit' unless unit.grade_value?(settings[:target_grade])

    unit.with_lock do
      seen = {}
      options = settings.merge(tutorial_stream: settings[:tutorial_stream] || unit.tutorial_streams.first)
      definitions.each { |definition| add_with_prerequisites!(unit, definition, seen, options) }
      placements = seen.values
      new_placement_ids = placements.select(&:previously_new_record?).map(&:id)
      # Queue the new task count under the import lock. An enqueue failure can then be retried with the import.
      RefreshUnitProjectTaskStatsJob.perform_async(unit.id, nil, new_placement_ids) if new_placement_ids.any?
      placement_ids = retry_existing ? placements.map(&:id) : new_placement_ids
      enqueue_backfills(unit, placement_ids, new_placement_ids) if placement_ids.any?
      placements
    end
  end

  def self.with_missing_links(placements)
    definitions = TaskDefinition.arel_table
    module_tasks = Task.arel_table
    module_projects = Project.arel_table
    teaching_projects = module_projects.alias('teaching_projects')
    linked_tasks = module_tasks.alias('linked_tasks')

    existing_links = Task.from(linked_tasks)
                         .select(linked_tasks[:id])
                         .where(linked_tasks[:module_task_id].eq(module_tasks[:id]))
                         .where(linked_tasks[:project_id].eq(teaching_projects[:id]))
                         .where(linked_tasks[:task_definition_id].eq(definitions[:id]))

    teaching_project_join = module_projects.join(teaching_projects)
                                           .on(teaching_projects[:user_id].eq(module_projects[:user_id]))
                                           .join_sources
    unlinked_tasks = Task.joins(:project, teaching_project_join)
                         .select(:id)
                         .where(module_tasks[:task_definition_id].eq(definitions[:module_task_definition_id]))
                         .where(teaching_projects[:unit_id].eq(definitions[:unit_id]))
                         .where(teaching_projects[:enrolled].eq(true))
                         .where.not(existing_links.arel.exists)

    placements.where.not(module_task_definition_id: nil).where(unlinked_tasks.arel.exists)
  end

  def self.enqueue_backfills(unit, placement_ids, new_placement_ids = [])
    ActiveRecord.after_all_transactions_commit do
      unit.with_lock do
        placements = unit.task_definitions.where(id: placement_ids)
        placements.where(id: new_placement_ids).or(with_missing_links(placements)).find_each do |placement|
          BackfillModuleTasksJob.enqueue_for(placement)
        end
      end
    end
  end

  def self.add_with_prerequisites!(unit, definition, seen, options)
    return seen[definition.id] if seen.key?(definition.id)

    placement = unit.task_definitions.find_or_create_by!(module_task_definition: definition) do |task_definition|
      task_definition.assign_attributes(options)
    end
    seen[definition.id] = placement

    definition.task_prerequisites.includes(:prerequisite).find_each do |requirement|
      prerequisite = add_with_prerequisites!(unit, requirement.prerequisite, seen, options)
      row = TaskPrerequisite.find_or_initialize_by(task_definition: placement, prerequisite: prerequisite)
      row.task_status_id = requirement.task_status_id
      row.save! if row.new_record? || row.changed?
    end

    placement
  end
  private_class_method :add_with_prerequisites!

  def self.refresh_prerequisites!(definition)
    definition.module_placements.includes(:unit).find_each do |placement|
      settings = placement.slice(:target_grade, :weighting, :start_date, :target_date, :due_date, :submission_opens_on, :tutorial_stream).symbolize_keys
      add!(unit: placement.unit, definition: definition, settings: settings, retry_existing: false)
      required_ids = definition.task_prerequisites.pluck(:prerequisite_id)
      placement.task_prerequisites.includes(:prerequisite).find_each do |row|
        row.destroy! if row.prerequisite.module_task_definition_id && !required_ids.include?(row.prerequisite.module_task_definition_id)
      end
    end
  end
end
