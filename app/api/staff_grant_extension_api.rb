require 'grape'

#
# API endpoint for staff to grant extensions to multiple students at once
#
class StaffGrantExtensionApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers
  helpers DbHelpers
  helpers SidekiqHelper

  before do
    authenticated?
    unless current_user.has_tutor_capability?
      error!(
        {
          error: 'Not authorized to grant extensions',
          code: 'UNAUTHORIZED',
          details: {}
        },
        403
      )
    end
  end

  desc 'Get the extensions each enrolled student has for a task',
       detail: 'Lists only students with granted extension weeks or extension requests waiting to be assessed.'
  params do
    requires :task_definition_id, type: Integer, desc: 'Task definition ID'
  end
  get '/units/:unit_id/task-extensions/:task_definition_id' do
    unit = Unit.find(params[:unit_id])
    unless authorise? current_user, unit, :grant_extensions
      error!({ error: 'Not authorised to view extensions for this unit' }, 403)
    end

    task_definition = unit.task_definitions.find(params[:task_definition_id])
    tasks = task_definition.tasks.joins(:project).where(projects: { unit_id: unit.id, enrolled: true })
    pending = ExtensionComment.where(task_id: tasks.select(:id), date_extension_assessed: nil).group(:task_id).count

    result = tasks.includes(:task_definition, project: :unit).filter_map do |task|
      pending_requests = pending.fetch(task.id, 0)
      next if task.extensions.zero? && pending_requests.zero?

      {
        project_id: task.project_id,
        extension_weeks: task.extensions,
        extension_date: task.extension_date,
        pending_requests: pending_requests
      }
    end

    present result, with: Grape::Presenters::Presenter
  rescue ActiveRecord::RecordNotFound
    error!({ error: 'Unit or task definition not found' }, 404)
  end

  desc 'Grant extensions to multiple students',
       detail: 'Starts a background job that grants an extension to each requested project for a task. ' \
               'The finished job result lists every requested project ID as a success, error, or ignored row.',
       success: Entities::SidekiqJobEntity,
       failure: [
         { code: 403, message: 'Not authorised, extensions disabled, or invalid weeks' },
         { code: 404, message: 'Unit or task definition not found' },
         { code: 409, message: 'Extensions are already being granted for this task' }
       ]
  params do
    requires :project_ids, type: Array[Integer], desc: 'List of project IDs to grant extensions to'
    requires :task_definition_id, type: Integer, desc: 'Task definition ID'
    requires :weeks_requested, type: Integer, desc: 'Number of weeks to extend by (1-4)'
    requires :comment, type: String, desc: 'Reason for extension (max 300 characters)'
  end
  post '/units/:unit_id/task-extensions' do
    unit = Unit.find(params[:unit_id])
    unless authorise? current_user, unit, :grant_extensions
      error!({ error: 'Not authorised to grant extensions for this unit' }, 403)
    end

    task_definition = unit.task_definitions.find(params[:task_definition_id])

    error!({ error: 'Extension weeks must be at least 1' }, 403) if params[:weeks_requested] < 1
    error!({ error: 'Extension weeks must be at most 4' }, 403) if params[:weeks_requested] > 4
    error!({ error: 'Extension reason must be at most 300 characters' }, 403) if params[:comment].length > 300
    error!({ error: 'Extensions are disabled for this unit.' }, 403) if unit.allow_flexible_dates

    # TODO: After merging 11.1.x, create notifications for successful grants.
    # Reuse the retained extension_granted.html.erb template.
    job_id = GrantStaffExtensionsJob.perform_async(
      current_user.id,
      unit.id,
      task_definition.id,
      params[:project_ids],
      params[:weeks_requested],
      params[:comment]
    )
    present setup_job(job_id), with: Entities::SidekiqJobEntity
  rescue ActiveRecord::RecordNotFound
    error!({ error: 'Unit or task definition not found' }, 404)
  end
end
