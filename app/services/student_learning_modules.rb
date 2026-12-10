# frozen_string_literal: true

class StudentLearningModules
  def initialize(user)
    @user = user
  end

  def visible?(unit_id)
    modules.exists?(id: unit_id)
  end

  def list
    catalogue
  end

  def module_for(unit_id)
    modules.find_by(id: unit_id)
  end

  def required_unit_codes(module_unit)
    required_placements.joins(:unit)
                       .where(module_task_definition_id: module_unit.task_definitions.select(:id))
                       .order('units.code')
                       .pluck(:module_task_definition_id, 'units.code')
                       .group_by(&:first)
                       .transform_values { |entries| entries.map(&:last).uniq }
  end

  private

  def projects
    Project.for_user(@user, false)
           .left_joins(unit: :teaching_period)
           .where(units: { learning_module: false })
           .where('units.teaching_period_id IS NULL OR teaching_periods.active_until > ?', Time.current)
  end

  def required_placements
    TaskDefinition.joins('INNER JOIN projects ON projects.unit_id = task_definitions.unit_id')
                  .where(projects: { id: projects.select(:id) })
                  .where('task_definitions.target_grade <= projects.target_grade')
                  .where.not(module_task_definition_id: nil)
  end

  def modules
    required_sources = required_placements.select(:module_task_definition_id)
    Unit.where(learning_module: true, id: TaskDefinition.where(id: required_sources).select(:unit_id))
  end

  def catalogue
    units = modules.includes(:task_definitions).order(:name, :id).to_a
    return [] if units.empty?

    projects_by_unit = projects.preload(:unit).index_by(&:unit_id)
    source_ids = units.flat_map { |unit| unit.task_definitions.map(&:id) }
    placements = TaskDefinition.where(unit_id: projects_by_unit.keys, module_task_definition_id: source_ids)
                               .select(:unit_id, :module_task_definition_id, :target_grade, :abbreviation)
                               .group_by(&:module_task_definition_id)
    statuses = Task.joins(:project)
                   .where(projects: { user_id: @user.id, unit_id: units.map(&:id) }, task_definition_id: source_ids)
                   .pluck(:task_definition_id, :task_status_id).to_h

    units.map do |unit|
      unit.slice(:id, :code, :name, :description).merge(
        tasks: unit.task_definitions.map do |definition|
          copies = placements.fetch(definition.id, []).map do |placement|
            project = projects_by_unit.fetch(placement.unit_id)
            {
              unit_code: project.unit.code,
              project_id: project.id,
              task_abbreviation: placement.abbreviation,
              required: placement.target_grade <= project.target_grade
            }
          end

          definition.slice(:id, :name, :abbreviation).merge(
            status: TaskStatus.id_to_key(statuses[definition.id]),
            placements: copies.sort_by { |placement| [placement[:unit_code], placement[:project_id]] }
          )
        end
      )
    end
  end
end
