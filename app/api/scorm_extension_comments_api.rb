require 'grape'

class ScormExtensionCommentsApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers
  helpers ScormHelpers

  before do
    authenticated?
  end

  desc 'Request a scorm extension for a task'
  params do
    requires :comment, type: String, desc: 'The details of the request'
  end
  post '/projects/:project_id/task_def_id/:task_definition_id/request_scorm_extension' do
    task = writable_scorm_task!(:request_scorm_extension)

    if task.task_definition.scorm_attempt_limit == 0
      error!({ message: 'This task allows unlimited attempts to complete the test' }, 400)
      return
    end

    result = task.apply_for_scorm_extension(current_user, params[:comment])
    present result.serialize(current_user), Grape::Presenters::Presenter
  end

  desc 'Assess a scorm extension for a task'
  params do
    requires :granted, type: Boolean, desc: 'Assess a scorm extension'
  end
  put '/projects/:project_id/task_def_id/:task_definition_id/assess_scorm_extension/:task_comment_id' do
    task = writable_scorm_task!(:assess_scorm_extension)

    task_comment = task.all_comments.where(type: 'ScormExtensionComment').find(params[:task_comment_id])
    unless task_comment.for_teaching_task?(task)
      error!({ error: 'This request belongs to another unit task' }, 403)
    end

    unless task_comment.assess_scorm_extension(current_user, params[:granted])
      if task_comment.errors.count >= 1
        error!({ error: task_comment.errors.full_messages.first }, 403)
      else
        error!({ error: 'Error saving scorm extension' }, 403)
      end
    end
    present task_comment.serialize(current_user), Grape::Presenters::Presenter
  end
end
