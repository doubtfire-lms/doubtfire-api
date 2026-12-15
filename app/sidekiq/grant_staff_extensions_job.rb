# frozen_string_literal: true

#
# Grants a staff extension to each requested project and stores a CSV-style result.
#
class GrantStaffExtensionsJob
  include Sidekiq::Job
  include Sidekiq::Status::Worker

  # One batch per task at a time, so overlapping batches cannot double-grant
  sidekiq_options queue: 'parallel',
                  lock: :until_executed,
                  lock_args_method: ->(args) { args[1, 2] },
                  on_conflict: :reject,
                  retry: false

  def perform(user_id, unit_id, task_definition_id, project_ids, weeks_requested, comment)
    user = User.find(user_id)
    unit = Unit.find(unit_id)
    task_definition = unit.task_definitions.find(task_definition_id)
    project_ids = project_ids.uniq

    total(project_ids.length)
    at(0, 'Granting extensions')

    result = { success: [], errors: [], ignored: [] }
    project_ids.each_with_index do |project_id, index|
      grant_for(unit, task_definition, user, project_id, weeks_requested, comment, result)
      at(index + 1, "Processed #{index + 1} of #{project_ids.length} students")
    end

    store(result: result.to_json)
  end

  private

  def grant_for(unit, task_definition, user, project_id, weeks_requested, comment, result)
    project = unit.projects.find_by(id: project_id)
    row = { project_id: project_id, username: project&.student&.username, name: project&.student&.name }

    if project.nil?
      result[:errors] << { row: row, message: 'Project not found in this unit' }
      return
    end

    unless project.enrolled
      result[:ignored] << { row: row, message: 'Student is no longer enrolled' }
      return
    end

    grant = nil
    # Own transaction so a failed grant leaves no partial extension comment
    ActiveRecord::Base.transaction(requires_new: true) do
      grant = ExtensionService.grant_extension(
        project.id, task_definition.id, user, weeks_requested, comment, is_staff_grant: true
      )
      raise ActiveRecord::Rollback unless grant[:success]
    end

    if grant[:success]
      extension = grant[:result]
      weeks = extension.extension_weeks
      result[:success] << { row: row, message: "#{weeks} #{'week'.pluralize(weeks)}: #{extension.extension_response}" }
    else
      result[:errors] << { row: row, message: grant[:error] }
    end
  rescue StandardError => e
    result[:errors] << { row: row, message: e.message }
  end
end
