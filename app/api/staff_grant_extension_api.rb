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
       detail: 'This endpoint allows staff to grant extensions to multiple projects at once for a specific task. The operation is atomic - either all extensions are granted or none are. Projects not found in the unit are automatically skipped without affecting the transaction.',
       success: [
         { code: 201, message: 'Extensions granted successfully' }
       ],
       failure: [
         { code: 400, message: 'Some extensions failed to be granted' },
         { code: 403, message: 'Not authorized to grant extensions for this unit' },
         { code: 404, message: 'Unit or task definition not found' },
         { code: 500, message: 'Internal server error' }
       ],
       response: {
         successful: [
           {
             student_id: 'Integer - ID of the student',
             project_id: 'Integer - ID of the project',
             weeks_requested: 'Integer - Number of weeks extension granted',
             extension_response: 'String - Human readable message with new due date',
             task_status: 'String - Updated status of the task'
           }
         ],
         failed: [
           {
             student_id: 'Integer - ID of the student',
             project_id: 'Integer - ID of the project',
             error: 'String - Error message explaining why extension failed'
           }
         ],
         skipped: [
           {
             project_id: 'Integer - ID of the project',
             reason: 'String - Reason why the project was skipped'
           }
         ]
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

    results = {
      successful: [],
      failed: [],
      skipped: []
    }
    failure = nil

    ActiveRecord::Base.transaction(requires_new: true) do
      params[:project_ids].each do |project_id|
        project = unit.projects.find_by(id: project_id)
        if project.nil?
          results[:skipped] << {
            project_id: project_id,
            reason: 'Project not found in unit'
          }
          next
        end
        result = ExtensionService.grant_extension(
          project.id,
          task_definition.id,
          current_user,
          params[:weeks_requested],
          params[:comment],
          is_staff_grant: true
        )
        if result[:success]
          extension_comment = result[:result]
          results[:successful] << {
            student_id: project.user_id,
            project_id: project.id,
            weeks_requested: extension_comment.extension_weeks,
            extension_response: extension_comment.extension_response,
            task_status: extension_comment.task.status
          }
        else
          results[:failed] << {
            student_id: project.user_id,
            project_id: project.id,
            error: result[:error]
          }
          if result[:status] == 403
            failure = { error: result[:error], status: 403 }
            raise ActiveRecord::Rollback
          end
        end
      end

      if results[:failed].any?
        failure = { error: 'Some extensions failed to be granted', status: 400 }
        raise ActiveRecord::Rollback
      end
    end

    if failure
      rolled_back = results[:successful].map do |grant|
        {
          student_id: grant[:student_id],
          project_id: grant[:project_id],
          error: 'Rolled back because another extension failed'
        }
      end
      results[:failed].concat(rolled_back)
      results[:successful].clear
      error!({ error: failure[:error], results: results }, failure[:status])
    end

    # TODO: After merging 11.1.x, create notifications for successful grants
    # after the transaction commits. Reuse the retained extension_granted.html.erb template.
    status 201
    present results, with: Grape::Presenters::Presenter
  rescue ActiveRecord::RecordNotFound
    error!({ error: 'Unit or task definition not found' }, 404)
  rescue StandardError
    error!({ error: 'An unexpected error occurred' }, 500)
  end
end
