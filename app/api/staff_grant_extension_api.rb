require 'grape'

#
# API endpoint for staff to grant extensions to multiple students at once
#
class StaffGrantExtensionApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers
  helpers DbHelpers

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

  desc 'Grant extensions to multiple students',
       detail: 'Grants an extension to each requested project for a task. Each project is processed on its own, ' \
               'and the result for every requested project ID is returned as a success, error, or ignored row.',
       success: [
         { code: 201, message: 'Requested projects processed' }
       ],
       failure: [
         { code: 403, message: 'Not authorised, extensions disabled, or invalid weeks' },
         { code: 404, message: 'Unit or task definition not found' }
       ],
       response: {
         success: [{ row: 'Hash - project_id, username and name', message: 'String - New due date' }],
         errors: [{ row: 'Hash - project_id, username and name', message: 'String - Why it failed' }],
         ignored: [{ row: 'Hash - project_id, username and name', message: 'String - Why it was ignored' }]
       }
  params do
    requires :project_ids, type: Array[Integer], desc: 'List of project IDs to grant extensions to'
    requires :task_definition_id, type: Integer, desc: 'Task definition ID'
    requires :weeks_requested, type: Integer, desc: 'Number of weeks to extend by (1-4)'
    requires :comment, type: String, desc: 'Reason for extension (max 300 characters)'
  end
  post '/units/:unit_id/staff-grant-extension' do
    unit = Unit.find(params[:unit_id])
    unless authorise? current_user, unit, :grant_extensions
      error!({ error: 'Not authorised to grant extensions for this unit' }, 403)
    end

    task_definition = unit.task_definitions.find(params[:task_definition_id])

    error!({ error: 'Extension weeks must be at least 1' }, 403) if params[:weeks_requested] < 1
    error!({ error: 'Extensions are disabled for this unit.' }, 403) if unit.allow_flexible_dates

    result = { success: [], errors: [], ignored: [] }

    params[:project_ids].uniq.each do |project_id|
      project = unit.projects.find_by(id: project_id)
      row = { project_id: project_id, username: project&.student&.username, name: project&.student&.name }

      if project.nil?
        result[:errors] << { row: row, message: 'Project not found in this unit' }
        next
      end

      unless project.enrolled
        result[:ignored] << { row: row, message: 'Student is no longer enrolled' }
        next
      end

      grant = nil
      # Own transaction so a failed grant leaves no partial extension comment
      ActiveRecord::Base.transaction(requires_new: true) do
        grant = ExtensionService.grant_extension(
          project.id,
          task_definition.id,
          current_user,
          params[:weeks_requested],
          params[:comment],
          is_staff_grant: true
        )
        raise ActiveRecord::Rollback unless grant[:success]
      end

      if grant[:success]
        extension = grant[:result]
        weeks = extension.extension_weeks
        result[:success] << {
          row: row,
          message: "#{weeks} #{'week'.pluralize(weeks)}: #{extension.extension_response}"
        }
      else
        result[:errors] << { row: row, message: grant[:error] }
      end
    end

    # TODO: After merging 11.1.x, create notifications for successful grants.
    # Reuse the retained extension_granted.html.erb template.
    status 201
    present result, with: Grape::Presenters::Presenter
  rescue ActiveRecord::RecordNotFound
    error!({ error: 'Unit or task definition not found' }, 404)
  end
end
