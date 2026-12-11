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

  def placements_for(module_unit)
    placement_details(module_unit.task_definitions.select(:id), projects.preload(:unit).index_by(&:unit_id))
  end

  def comment_task(task, reply_to: nil)
    return task unless task.module_source?

    teaching_projects = projects.preload(:unit).index_by(&:unit_id)
    placements = TaskDefinition.where(module_task_definition_id: task.task_definition_id, unit_id: teaching_projects.keys)
                               .order(:unit_id).index_by(&:unit_id)
    reply_unit_id = reply_to&.teaching_task&.project&.unit_id
    submission_unit_id = task.task_submissions.where(source_unit_id: placements.keys)
                             .order(submission_time: :desc, id: :desc).pick(:source_unit_id)

    [reply_unit_id, submission_unit_id, *placements.keys].compact.uniq.each do |unit_id|
      placement = placements[unit_id]
      next unless placement

      project = teaching_projects.fetch(unit_id)
      tutor = project.tutor_for(placement)
      next if tutor.nil? || tutor == @user

      linked_task = project.link_module_task!(placement, task)
      return linked_task if linked_task
    end

    nil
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

  def placement_details(source_ids, projects_by_unit)
    TaskDefinition.where(unit_id: projects_by_unit.keys, module_task_definition_id: source_ids)
                  .select(:unit_id, :module_task_definition_id, :target_grade, :abbreviation, :submission_opens_on, :start_date, :target_date)
                  .group_by(&:module_task_definition_id).transform_values do |placements|
      links = placements.map do |placement|
        project = projects_by_unit.fetch(placement.unit_id)
        {
          unit_code: project.unit.code,
          project_id: project.id,
          task_abbreviation: placement.abbreviation,
          required: placement.target_grade <= project.target_grade,
          submission_opens_on: placement.submission_opens_on,
          start_date: placement.start_date&.strftime('%Y-%m-%d'),
          target_date: placement.target_date&.strftime('%Y-%m-%d')
        }
      end
      links.sort_by { |placement| [placement[:unit_code], placement[:project_id]] }
    end
  end

  def catalogue
    units = modules.includes(:task_definitions).order(:name, :id).to_a
    return [] if units.empty?

    projects_by_unit = projects.preload(:unit).index_by(&:unit_id)
    source_ids = units.flat_map { |unit| unit.task_definitions.map(&:id) }
    placements = placement_details(source_ids, projects_by_unit)
    statuses = Task.joins(:project)
                   .where(projects: { user_id: @user.id, unit_id: units.map(&:id) }, task_definition_id: source_ids)
                   .pluck(:task_definition_id, :task_status_id).to_h

    units.map do |unit|
      unit.slice(:id, :code, :name, :description).merge(
        tasks: unit.task_definitions.map do |definition|
          definition.slice(:id, :name, :abbreviation).merge(
            status: TaskStatus.id_to_key(statuses[definition.id]),
            placements: placements.fetch(definition.id, [])
          )
        end
      )
    end
  end
end
