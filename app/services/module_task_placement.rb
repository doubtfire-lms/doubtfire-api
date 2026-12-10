class ModuleTaskPlacement
  def self.add!(unit:, definition:, settings:)
    add_all!(unit: unit, definitions: [definition], settings: settings).first
  end

  def self.add_all!(unit:, definitions:, settings:)
    raise ArgumentError, 'A learning module cannot import tasks' if unit.learning_module?
    raise ArgumentError, 'Task must belong to a learning module' unless definitions.all?(&:module_source?)
    raise ArgumentError, 'Target grade is not enabled for this unit' unless unit.grade_value?(settings[:target_grade])

    unit.with_lock do
      seen = {}
      options = settings.merge(tutorial_stream: settings[:tutorial_stream] || unit.tutorial_streams.first)
      definitions.each { |definition| add_with_prerequisites!(unit, definition, seen, options) }
      new_placement_ids = seen.values.select(&:previously_new_record?).map(&:id)
      enqueue_backfills(unit, new_placement_ids) if new_placement_ids.any?
      seen.values
    end
  end

  def self.enqueue_backfills(unit, placement_ids)
    ActiveRecord.after_all_transactions_commit do
      unit.with_lock do
        unit.task_definitions.where(id: placement_ids).find_each do |placement|
          BackfillModuleTasksJob.perform_async(unit.id, [placement.id], placement.module_task_definition_id)
        end
      end
      RefreshUnitProjectTaskStatsJob.perform_async(unit.id)
    end
  end
  private_class_method :enqueue_backfills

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
      settings = {
        target_grade: placement.target_grade,
        weighting: placement.weighting,
        start_date: placement.start_date,
        target_date: placement.target_date,
        due_date: placement.due_date,
        submission_opens_on: placement.submission_opens_on,
        tutorial_stream: placement.tutorial_stream
      }
      add!(unit: placement.unit, definition: definition, settings: settings)
      required_ids = definition.task_prerequisites.pluck(:prerequisite_id)
      placement.task_prerequisites.includes(:prerequisite).find_each do |row|
        row.destroy! if row.prerequisite.module_task_definition_id && !required_ids.include?(row.prerequisite.module_task_definition_id)
      end
    end
  end
end
