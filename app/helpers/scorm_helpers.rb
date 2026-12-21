# frozen_string_literal: true

module ScormHelpers
  def writable_scorm_task!(action)
    project = Project.find(params[:project_id])
    definition = project.unit.task_definitions.find(params[:task_definition_id])
    if project.unit.learning_module?
      error!({ error: 'Open this task in a teaching unit to manage the knowledge check.' }, 403)
    end

    # Check access before creating a placement or its module task.
    task = project.tasks.find_or_initialize_by(task_definition: definition)
    unless authorise?(current_user, task, action, task.method(:specific_permission_hash))
      error!({ error: 'Not authorised to perform this knowledge check action' }, 403)
    end

    if definition.module_task_definition_id?
      historical = task.persisted? ? task.historical_module_task? : !project.module_progress_active?
      error!({ error: ModuleTaskSync::READ_ONLY_MESSAGE }, 403) if historical
    end

    task.persisted? ? task : project.task_for_task_definition(definition)
  end
end
