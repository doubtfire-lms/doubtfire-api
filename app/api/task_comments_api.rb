require 'grape'

class TaskCommentsApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers
  helpers FileStreamHelper

  before do
    authenticated?
  end

  desc 'Add a new comment to a task'
  params do
    optional :comment, type: String, desc: 'The comment text to add to the task'
    optional :attachment, type: File, desc: 'Image, sound, PDF or video comment file'
    optional :reply_to_id, type: Integer, desc: 'The comment to which this comment is replying'
  end
  post '/projects/:project_id/task_def_id/:task_definition_id/comments' do
    project = Project.find(params[:project_id])
    task_definition = project.unit.task_definitions.find(params[:task_definition_id])

    unless authorise? current_user, project, :make_submission
      error!({ error: 'Not authorised to create a comment for this task' }, 403)
    end

    text_comment = params[:comment]
    attached_file = params[:attachment]
    reply_to_id = params[:reply_to_id]

    task = project.task_for_task_definition(task_definition)
    reply_to = task.all_comments.find_by(id: reply_to_id) if reply_to_id.present?
    error!({ error: 'Original comment is not in this task.' }, 404) if reply_to_id.present? && reply_to.nil?

    if task.module_source?
      task = StudentLearningModules.new(current_user).comment_task(task, reply_to: reply_to)
      error!({ error: 'No active teaching unit can receive comments on this module task.' }, 422) unless task
    end

    if task.active_overflow_task_claim
      unit_role = task.unit.unit_role_for(current_user)
      if unit_role && unit_role.id != task.overflow_task_claim.claimed_by_unit_role_id
        error!({ error: 'This task is currently being reviewed by another tutor. Please try again later.' }, 403)
      end
    end

    if attached_file.present?
      error!({ error: "Attachment is empty." }) if File.size?(attached_file["tempfile"].path).blank?
      error!({ error: "Attachment exceeds the maximum attachment size of 30MB." }) unless File.size?(attached_file["tempfile"].path) < 30_000_000
    end

    type_string = content_type.to_s

    logger.info("#{current_user.username} - added comment for task #{task.id} (#{task_definition.abbreviation})")

    if attached_file.blank?
      error!({ error: 'Comment text is empty, unable to add new comment' }, 403) if text_comment.blank?
      result = task.add_text_comment(current_user, text_comment, reply_to_id)
    else
      file_result = FileHelper.accept_file(attached_file, 'comment attachment - TaskComment', 'comment_attachment')
      unless file_result[:accepted]
        error!({ error: "File is not an accptable format: #{file_result[:msg]}" }, 403)
      end

      result = task.add_comment_with_attachment(current_user, attached_file, reply_to_id)
    end

    if result.nil?
      error!({ error: 'No comment added. Comment duplicates last comment, so ignored.' }, 403)
    else

      SessionTracker.record_assessment_activity(
        action: 'add-comment',
        user: current_user,
        project: task.project,
        ip_address: request.ip,
        task: task
      )

      present result.serialize(current_user), with: Grape::Presenters::Presenter
    end
  end

  desc 'Get an attachment related to a task comment'
  params do
    optional :as_attachment, type: Boolean, desc: 'Whether or not to download file as attachment. Default is false.'
  end
  get '/projects/:project_id/task_def_id/:task_definition_id/comments/:id' do
    project = Project.find(params[:project_id])
    task_definition = project.unit.task_definitions.find(params[:task_definition_id])

    unless authorise? current_user, project, :get
      error!({ error: 'You cannot read the comments for this task' }, 403)
    end

    if project.has_task_for_task_definition? task_definition
      task = project.task_for_task_definition(task_definition)

      comment = task.all_comments.find(params[:id])

      error!({ error: 'No attachment for this comment.' }, 404) unless %w(audio image pdf).include? comment.content_type

      error!({ error: 'File missing' }, 404) unless File.exist? comment.attachment_path

      # Set return content type
      content_type comment.attachment_mime_type

      env['api.format'] = :binary

      # mark as attachment
      if params[:as_attachment]
        header['Content-Disposition'] = "attachment; filename=#{comment.attachment_file_name}"
      end

      SessionTracker.record_assessment_activity(
        action: 'get-comment-attachment',
        user: current_user,
        project: project,
        ip_address: request.ip,
        task: task
      )

      stream_file comment.attachment_path
    end
  end

  desc 'Get the comments related to a task'
  get '/projects/:project_id/task_def_id/:task_definition_id/comments' do
    project = Project.find(params[:project_id])
    task_definition = project.unit.task_definitions.find(params[:task_definition_id])

    unless authorise? current_user, project, :get
      error!({ error: 'You cannot read the comments for this task' }, 403)
    end

    if project.has_task_for_task_definition? task_definition
      task = project.task_for_task_definition(task_definition)

      comments = task.all_comments.order(:created_at, :id)
      result = comments.map { |c| c.serialize(current_user) }
      # result = task.comments_for_user(current_user)
      # result.each do |d| end # cache results...

      # mark every comment type except for DiscussionComments so we don't mark it as read.
      comments_to_mark_as_read = comments.where("TYPE is null OR TYPE != 'DiscussionComment'")
      task.mark_comments_as_read(current_user, comments_to_mark_as_read)
      Notification.mark_task_read(current_user, task)
    else
      result = []
    end

    SessionTracker.record_assessment_activity(
      action: 'get-comments',
      user: current_user,
      project: project,
      ip_address: request.ip,
      task: task
    )

    present result, with: Grape::Presenters::Presenter
  end

  desc 'Delete a comment'
  delete '/projects/:project_id/task_def_id/:task_definition_id/comments/:id' do
    project = Project.find(params[:project_id])
    task_definition = project.unit.task_definitions.find(params[:task_definition_id])

    unless authorise? current_user, project, :get
      error!({ error: 'You cannot read the comments for this task' }, 403)
    end

    task = project.task_for_task_definition(task_definition)
    task_comment = task.all_comments.find(params[:id])

    key = if current_user == task_comment.user
            :delete_own_comment
          else
            :delete_other_comment
          end

    unless authorise? current_user, task, key
      error!({ error: 'Not authorised to delete this comment' }, 403)
    end

    # Comments that don't reveal a delete button
    protected_comment_types = [
      AssessmentComment,
      DiscussTimeoutComment,
      SystemComment,
      ExtensionComment,
      SubmissionComment,
      ScormComment,
      TaskCheckedInComment,
      TaskDiscussedComment,
      TaskFeedbackReviewRequestComment,
      TaskStatusComment
    ]

    if protected_comment_types.any? { |comment_type| task_comment.is_a?(comment_type) }
      error!({ error: 'This comment type cannot be deleted' }, 403)
    end

    if task.module_task_id? && key == :delete_other_comment && task_comment.user_id != project.user_id &&
       project.unit.unit_role_for(current_user)&.is_tutor?
      error!({ error: 'Tutors can only delete their own feedback' }, 403)
    end

    task_comment.destroy
    # Clients treat this event as a signal to refetch the full comment list.
    ActiveRecord.after_all_transactions_commit { task.broadcast_group_event('comment_created') } if task_comment.destroyed?

    SessionTracker.record_assessment_activity(
      action: 'delete-comment',
      user: current_user,
      project: project,
      ip_address: request.ip,
      task: task
    )

    present false
  end

  desc 'Edit a comment'
  params do
    requires :comment, type: String, desc: 'The updated comment text'
  end
  put '/projects/:project_id/task_def_id/:task_definition_id/comments/:id' do
    project = Project.find(params[:project_id])
    task_definition = project.unit.task_definitions.find(params[:task_definition_id])

    unless authorise? current_user, project, :make_submission
      error!({ error: 'Not authorised to edit this comment' }, 403)
    end

    task = project.task_for_task_definition(task_definition)
    task_comment = task.all_comments.find(params[:id])

    unless task_comment.user == current_user
      error!({ error: 'You can only edit your own comments' }, 403)
    end

    unless task_comment.content_type.blank? || task_comment.content_type == 'text'
      error!({ error: 'Only text comments can be edited' }, 403)
    end

    if task_comment.created_at < 10.minutes.ago
      error!({ error: 'Comments can only be edited within 10 minutes of being created' }, 403)
    end

    if params[:comment].blank?
      error!({ error: 'Comment text is empty, unable to update comment' }, 403)
    end

    task_comment.comment = params[:comment]

    unless task_comment.save
      error!({ error: task_comment.errors.full_messages.to_sentence.presence || 'Unable to update comment' }, 403)
    end
    ActiveRecord.after_all_transactions_commit { task.broadcast_group_event('comment_created') } if task_comment.saved_change_to_comment?

    SessionTracker.record_assessment_activity(
      action: 'edit-comment',
      user: current_user,
      project: project,
      ip_address: request.ip,
      task: task
    )

    present task_comment.serialize(current_user), with: Grape::Presenters::Presenter
  end

  desc 'Mark a comment as unread'
  post '/projects/:project_id/task_def_id/:task_definition_id/comments/:id' do
    project = Project.find(params[:project_id])
    task_definition = project.unit.task_definitions.find(params[:task_definition_id])

    unless authorise? current_user, project, :make_submission
      error!({ error: 'Not authorised to mark comment as unread' }, 403)
    end

    task = project.task_for_task_definition(task_definition)

    task_comment = task.all_comments.find(params[:id])
    task_comment.mark_as_unread(current_user)
    Notification.reopen_from_comment(task_comment, current_user)

    SessionTracker.record_assessment_activity(
      action: 'mark-comment-unread',
      user: current_user,
      project: project,
      ip_address: request.ip,
      task: task
    )

    present task_comment.serialize(current_user), with: Grape::Presenters::Presenter
  end
end
