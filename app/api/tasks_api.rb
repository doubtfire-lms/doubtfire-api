require 'grape'

class TasksApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers
  helpers FileStreamHelper
  helpers SkillProgressHelpers

  before do
    authenticated?
  end

  #
  # Tasks only used for the task summary stats view...
  #
  desc "Get all the current user's tasks"
  params do
    requires :unit_id, type: Integer, desc: 'Unit to fetch the task details for'
  end
  get '/tasks' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :get_students
      error!({ error: 'You do not have permission to read these task details' }, 403)
    end

    result = unit.student_tasks
                 .joins(:task_status)
                 .joins('LEFT OUTER JOIN tutorial_enrolments ON tutorial_enrolments.project_id = projects.id')
                 .joins('LEFT OUTER JOIN tutorials ON tutorial_enrolments.tutorial_id = tutorials.id AND (tutorials.tutorial_stream_id = task_definitions.tutorial_stream_id OR tutorials.tutorial_stream_id IS NULL)')
                 .select(
                   'tasks.id',
                   'task_statuses.id as status_id',
                   'task_definition_id',
                   'tutorials.id AS tutorial_id',
                   'tutorials.tutorial_stream_id AS tutorial_stream_id'
                 )
                 .where('tasks.task_status_id > 1')
                 .map do |r|
      {
        id: r.id,
        task_definition_id: r.task_definition_id,
        status: TaskStatus.id_to_key(r.status_id),
        tutorial_id: r.tutorial_id,
        tutorial_stream_id: r.tutorial_stream_id
      }
    end

    present result, with: Grape::Presenters::Presenter
  end

  desc 'Refresh the most frequently changed task details for a project - allowing easy refresh of student details'
  params do
    requires :project_id, type: Integer, desc: 'The id of the project with the task, or tasks to get'
    requires :task_definition_id, type: Integer, desc: 'The id of the task definition to get, when not provided all tasks are returned'
  end
  get '/projects/:project_id/refresh_tasks/:task_definition_id' do
    project = Project.find(params[:project_id])

    unless authorise? current_user, project, :get
      error!({ error: 'You do not have permission to access this project' }, 403)
    end

    # Same rows and entity as the project's task list, so dates and nils serialise identically
    result = project.task_details_for_shallow_serializer(current_user, task_definition_id: params[:task_definition_id])

    if params[:task_definition_id].present?
      result = result.first
    end

    present result, with: Entities::TaskEntity
  end

  desc 'Open an imported module task for a student project'
  post '/projects/:project_id/task_def_id/:task_definition_id/module_task' do
    project = Project.find(params[:project_id])
    unless project.enrolled? && authorise?(current_user, project, :get)
      error!({ error: 'You do not have permission to access this project' }, 403)
    end

    definition = project.unit.task_definitions.where.not(module_task_definition_id: nil).find(params[:task_definition_id])
    error!({ error: ModuleTaskSync::READ_ONLY_MESSAGE }, 403) unless project.module_progress_active?
    project.task_for_task_definition(definition)
    result = project.task_details_for_shallow_serializer(current_user, task_definition_id: definition.id).first
    present result, with: Entities::TaskEntity, in_project: true
  end

  desc 'Pin a task to the user\'s task inbox'
  params do
    requires :id, type: Integer, desc: 'The ID of the task to be pinned'
  end
  post '/tasks/:id/pin' do
    task = Task.find(params[:id])

    unless authorise? current_user, task.unit, :provide_feedback
      error!({ error: 'Not authorised to pin task' }, 403)
    end

    TaskPin.find_or_create_by(task: task, user: current_user)

    present true, Grape::Presenters::Presenter
  end

  desc 'Unpin a task from the user\'s task inbox'
  params do
    requires :id, type: Integer, desc: 'The ID of the task to be unpinned'
  end
  delete '/tasks/:id/pin' do
    TaskPin.find_by!(user: current_user, task_id: params[:id]).destroy
    present true, Grape::Presenters::Presenter
  end

  desc 'Update the planned date for a task - when date flexibility is allowed'
  params do
    requires :id, type: Integer, desc: 'The project id to locate'
    requires :task_definition_id, type: Integer, desc: 'The id of the task definition of the task to update in this project'
    requires :extensions, type: Integer, desc: 'The number of weeks to adjust the original planned date by'
  end
  put '/projects/:id/task_def_id/:task_definition_id/plan' do
    project = Project.find(params[:id])
    task_definition = project.unit.task_definitions.find(params[:task_definition_id])

    # check the user can put this task
    if authorise? current_user, project, :make_submission
      # Check unit allows planned date changes
      unless project.unit.allow_flexible_dates && !project.unit.learning_module?
        error!({ error: 'This unit does not allow you to adjust due dates.' }, 403)
      end

      task = project.task_for_task_definition(task_definition)

      # update the planned date
      task.extensions = params[:extensions]
      task.save!

      TaskComment.create(
        task: task,
        user: current_user,
        comment: "Planned date adjusted to #{task.due_date.strftime('%d %b')}.",
        content_type: :plan,
        attention_audience: :none,
        recipient: project.student,
        extension_weeks: params[:extensions]
      )

      present task, with: Entities::TaskEntity, include_other_projects: true, update_only: true
    else
      error!({ error: "You are not permitted to adjust the plan." }, 403)
    end
  end

  desc 'Sign off the student-selected skills on the current submission'
  params do
    requires :id, type: Integer
    requires :task_definition_id, type: Integer
    requires :claim_ids, type: Array[Integer], allow_blank: false
  end
  put '/projects/:id/task_def_id/:task_definition_id/skill_claim_review' do
    project = Project.find(params[:id])
    task = project.tasks.find_by!(task_definition_id: params[:task_definition_id])
    verified_at = task.verify_skill_claims!(current_user, params[:claim_ids])
    task.broadcast_group_event('skill_claims_verified')
    { verified_at: verified_at }
  rescue SkillEvidence::ReviewNotPermitted => e
    error!({ error: e.message }, 403)
  rescue SkillEvidence::InvalidClaim => e
    error!({ error: e.message }, 422)
  end

  desc 'Update a task using its related project and task definition'
  params do
    # requires :id, type: Integer, desc: 'The project id to locate'
    # requires :task_definition_id, type: Integer, desc: 'The id of the task definition of the task to update in this project'
    optional :trigger, type: String, desc: 'New status'
    optional :include_in_portfolio, type: Boolean, desc: 'Indicate if this task should be in the portfolio'
    optional :grade, type: Integer, desc: 'Grade value if task is a graded task (required if task definition is a graded task)'
    optional :quality_pts, type: Integer, desc: 'Quality points value if task has quality assessment'
    optional :discussed, type: Boolean, desc: 'Mark task as discussed'
    optional :trigger_recursive_fix, desc: 'If marking fix and resubmit, recursively update preqreuisite submissions to fix'
    optional :reuse_existing_submission, type: Boolean, desc: 'Staff may reuse submitted evidence when requesting feedback'
    optional :resubmit_file_keys, type: Array[String], desc: 'When marking fix and resubmit, the upload requirement keys the student must replace'
    optional :skill_claims, type: Array do
      requires :skill_level_id, type: Integer
      requires :justification, type: String
    end
  end
  put '/projects/:id/task_def_id/:task_definition_id' do
    project = Project.find(params[:id])
    grade = params[:grade]
    task_definition = project.unit.task_definitions.find(params[:task_definition_id])
    needs_upload_docs = !task_definition.upload_requirements.empty?

    # check the user can put this task
    if authorise? current_user, project, :make_submission
      if task_definition.module_task_definition_id? && (params[:trigger].present? || !grade.nil?) && !project.module_progress_active?
        error!({ error: ModuleTaskSync::READ_ONLY_MESSAGE }, 403)
      end

      if project.unit.learning_module? && params[:trigger].present? &&
         TaskStatus.status_for_name(params[:trigger]).in?([TaskStatus.ready_for_feedback, TaskStatus.assess_in_portfolio])
        error!({ error: 'Open this task in a teaching unit to submit your work.' }, 403)
      end

      if params[:trigger].present? && task_definition.staff_managed_task && !authorise?(current_user, project, :assess)
        error!({ error: 'Only teaching staff can change the status of this task.' }, 403)
      end

      if !grade.nil? && !authorise?(current_user, project, :assess)
        error!({ error: 'Not authorised to grade this task' }, 403)
      end

      resubmit_file_keys = params[:resubmit_file_keys]
      unless resubmit_file_keys.nil?
        error!({ error: 'Only teaching staff can choose which files need fixing.' }, 403) unless authorise?(current_user, project, :assess)
        error!({ error: 'Files to fix can only be chosen when marking a task Fix and Resubmit.' }, 400) unless params[:trigger] == 'fix_and_resubmit'

        unknown_keys = resubmit_file_keys - task_definition.upload_requirements.map { |req| req['key'] }
        error!({ error: "This task has no upload requirement #{unknown_keys.to_sentence}." }, 400) if unknown_keys.any?
      end

      task = project.task_for_task_definition(task_definition)
      mark_as_discussed = params[:discussed] == true && authorise?(current_user, project, :assess)
      target = TaskStatus.status_for_name(params[:trigger].to_s)
      if params[:skill_claims].present?
        error!({ error: 'Skill claims require a new file upload for Ready for Feedback.' }, 422)
      end

      # if trigger supplied...
      unless params[:trigger].nil?
        reuse_existing_submission = params[:reuse_existing_submission] == true
        if reuse_existing_submission && (params[:trigger] != 'ready_for_feedback' ||
           !authorise?(current_user, project, :assess))
          error!({ error: 'Not authorised to reuse an existing submission.' }, 403)
        end

        # Check if they should be using portfolio_evidence api
        if needs_upload_docs && target == TaskStatus.ready_for_feedback && !reuse_existing_submission
          error!({ error: 'Cannot set this task status to ready to mark without uploading documents.' }, 403)
        end

        if reuse_existing_submission &&
           (task.task_status == TaskStatus.ready_for_feedback || !task.has_pdf || task.submission_date.nil?)
          error!({ error: 'This task has no existing submission available for feedback.' }, 409)
        end

        if %w[ready_for_feedback assess_in_portfolio].include?(params[:trigger]) &&
           !authorise?(current_user, project, :assess) && (opening_error = task.submission_not_open_error)
          error!({ error: opening_error }, 403)
        end

        if !needs_upload_docs && %w[ready_for_feedback assess_in_portfolio].include?(params[:trigger]) &&
           (prerequisite_error = task.unmet_prerequisite_error)
          error!({ error: prerequisite_error }, 409)
        end

        if params[:trigger] == 'assess_in_portfolio' && !authorise?(current_user, project, :assess)
          # Prevent students from upading status if task definition doesn't enable it
          if !task_definition.assess_in_portfolio_only
            error!({ error: 'Cannot set this task status to assess in portfolio if task definition doesnt allow it.' }, 403)
          elsif needs_upload_docs
            # Prevent students from updating status without uploading files
            error!({ error: 'Cannot set this task status to assess in portfolio without uploading documents.' }, 403)
          end
        end

        if task.group_task? && !task.group
          error!({ error: "This task requires a group. Ensure you are in a group for the unit's #{task.task_definition.group_set.name}" }, 403)
        end

        if task.task_definition.assess_in_portfolio_only && params[:trigger] == 'complete'
          error!({ error: 'This task can only be assessed in portfolio.' }, 403)
        end

        if task.task_definition.requires_discussion && params[:trigger] == 'complete' &&
           !task.has_discussed_in_class_comment? && !mark_as_discussed
          error!({ error: 'This task must be discussed in class before it can be marked complete.' }, 403)
        end

        logger.info "#{current_user.username} assessing task #{task.id} to #{params[:trigger]}"
        begin
          task.discussion_confirmed_for_transition = mark_as_discussed
          result = if reuse_existing_submission
                     task.reuse_existing_submission_for_feedback(current_user)
                   else
                     task.with_assessment_lock do
                       changed = task.trigger_transition(
                         trigger: params[:trigger],
                         by_user: current_user,
                         quality: params[:quality_pts],
                         recursive_fix: params[:trigger_recursive_fix],
                         check_feedback: true
                       )
                       raise ActiveRecord::Rollback unless changed

                       changed
                     end
                   end
        ensure
          task.discussion_confirmed_for_transition = false
        end

        if result.nil? && task.errors.any?
          error!({ error: task.errors.full_messages.to_sentence }, 403)
        end
        if result.nil? && reuse_existing_submission
          error!({ error: 'This task cannot reuse its existing submission for feedback.' }, 409)
        end
        if result.nil? && task.task_definition.restrict_status_updates
          error!({ error: 'This task can only be updated by your tutor.' }, 403)
        end
        task.add_discussed_comment(current_user) if result && mark_as_discussed

        # A new Fix and Resubmit from staff replaces any earlier choice of files to fix.
        if result && task.fix_and_resubmit? && params[:trigger] == 'fix_and_resubmit' && authorise?(current_user, project, :assess)
          task.request_files_to_fix!(resubmit_file_keys || [], current_user)
        end

        SessionTracker.record_assessment_activity(
          action: "assessing",
          user: current_user,
          project: project,
          ip_address: request.ip,
          task: task
        )
      end

      task.add_discussed_comment(current_user) if params[:trigger].nil? && mark_as_discussed

      # if grade was supplied
      unless grade.nil?
        # try to grade the task
        task.grade_task grade, self
      end

      # if include in portfolio supplied
      unless params[:include_in_portfolio].nil?
        task.include_in_portfolio = params[:include_in_portfolio]
        task.save
      end

      present task, with: Entities::TaskEntity, include_other_projects: true, update_only: true
    else
      error!({ error: "Couldn't find Task with id=#{params[:id]}" }, 403)
    end
  rescue SkillEvidence::InvalidClaim => e
    error!({ error: e.message }, 422)
  end

  desc 'Check in a student for a specific task.'
  post '/projects/:id/task_def_id/:task_definition_id/check_in' do
    project = Project.find(params[:id])

    unless authorise?(current_user, project, :assess)
      error!({ error: 'You do not have permission to assess this task.' }, 403)
    end

    task_definition = project.unit.task_definitions.find(params[:task_definition_id])
    task = project.task_for_task_definition(task_definition)

    task.add_checked_in_comment(current_user)
  end

  desc 'Get submission details, including availability of the PDF and original files'
  params do
    requires :id, type: Integer, desc: 'The project id to locate'
    requires :task_definition_id, type: Integer, desc: 'The id of the task definition of the task to update in this project'
  end
  get '/projects/:id/task_def_id/:task_definition_id/submission_details' do
    # Get the project and task_definition based on uploaded details.
    project = Project.find(params[:id])
    task_definition = project.unit.task_definitions.find(params[:task_definition_id])

    # check the user can put this task
    error!(error: 'You do not have permission to read submissions for this project.') unless authorise? current_user, project, :get_submission

    needs_upload_docs = !task_definition.upload_requirements.empty?

    task = project.tasks.find_by(task_definition: task_definition)
    unit_role = project.unit.unit_role_for(current_user)

    result = if needs_upload_docs && task
               # return the details as json
               {
                 has_pdf: task.has_pdf,
                 has_submission_files: task.has_done_file?,
                 submission_date: task.submission_date,
                 processing_pdf: task.processing_pdf?
               }
             else
               {
                 has_pdf: false,
                 has_submission_files: false,
                 processing_pdf: false
               }
             end

    if task_definition.module_task_definition_id?
      result[:historical_module_task] = task ? task.historical_module_task? : !project.module_progress_active?
    end
    result[:task_status] = task.task_status.status_key if task && (needs_upload_docs || task_definition.allow_student_skill_selection?)
    evidence = task ? task.effective_skill_evidences.current.includes(skill_level: :skill) : []
    if current_user.id == project.user_id
      result[:skill_progress] = task_skill_progress(task_definition, task, evidence)
    elsif task
      evidence = evidence.student_selected
    end

    result[:skill_claims] = evidence.filter_map do |claim|
      next unless claim.justification

      level = claim.skill_level
      {
        id: claim.id, skill_level_id: level.id, skill_id: level.skill_id,
        code: level.skill.code, name: level.skill.name, rank: level.rank,
        level_name: level.name, description: level.description,
        justification: claim.justification, verified_at: claim.verified_by_id && claim.verified_at,
        endorsed_at: claim.endorsed_at
      }
    end

    result[:can_review_skill_claims] = result[:skill_claims].any? && task.can_review_skill_claims?(current_user)

    # A marker per required file saying whether it has been uploaded, without the files.
    # A group member with no task record yet still shares the group's saved files.
    if needs_upload_docs
      marker_task = task || Task.new(project: project, task_definition: task_definition, task_status_id: 1)
      result[:required_files] = SubmissionWorkingFile.required_file_markers(marker_task)
    end

    # Expose task claim to staff only
    if unit_role
      result[:claimed_by_unit_role_id] = task&.active_overflow_task_claim&.claimed_by_unit_role_id
    end

    SessionTracker.record_assessment_activity(
      action: 'get-submission-details',
      user: current_user,
      project: project,
      ip_address: request.ip,
      task: task
    )

    present result, with: Grape::Presenters::Presenter
  end

  desc 'Get the files associated with a submission'
  params do
    requires :id, type: Integer, desc: 'The project id to locate'
    requires :task_definition_id, type: Integer, desc: 'The id of the task definition of the task to get the files from'
  end
  get '/projects/:id/task_def_id/:task_definition_id/submission_files' do
    # Get the project and task_definition based on uploaded details.
    project = Project.find(params[:id])
    task_definition = project.unit.task_definitions.find(params[:task_definition_id])

    # check the user can put this task
    error!(error: 'You do not have permission to read submissions for this project.') unless authorise? current_user, project, :get_submission

    # Get the actual task...
    task = project.task_for_task_definition(task_definition)
    SessionTracker.record_assessment_activity(
      action: 'get-submission-files',
      user: current_user,
      project: project,
      ip_address: request.ip,
      task: task
    )

    # Find the file
    file_loc = task.downloadable_submission_zip_path

    if file_loc.nil? || !File.exist?(file_loc)
      file_loc = Rails.root.join('public/resources/FileNotFound.pdf')
      header['Content-Disposition'] = 'attachment; filename=FileNotFound.pdf'
    else
      header['Content-Disposition'] = "attachment; filename=#{project.student.username}-#{task.task_definition.abbreviation}.zip"
    end

    # Set download headers...
    content_type 'application/octet-stream'

    # Return the file data
    stream_file file_loc
  end

  desc 'Update the target dates for a task - when date flexibility is allowed'
  params do
    requires :id, type: Integer, desc: 'The project id to locate'
    requires :task_definition_id, type: Integer, desc: 'The id of the task definition of the task to update in this project'
    requires :target_start_date, type: Date, desc: 'Target date to start the task'
    requires :target_due_date, type: Date, desc: 'Target date to submit the task'
  end
  put '/projects/:id/task_def_id/:task_definition_id/target_dates' do
    project = Project.find(params[:id])
    task_definition = project.unit.task_definitions.find(params[:task_definition_id])

    # check the user can put this task
    if authorise? current_user, project, :make_submission
      # Check unit allows planned date changes
      unless project.unit.allow_flexible_dates || project.unit.learning_module?
        error!({ error: 'This unit does not allow you to adjust due dates.' }, 403)
      end

      task = project.task_for_task_definition(task_definition)

      if task.target_start_date == params[:target_start_date] && task.target_due_date == params[:target_due_date]
        present task, with: Entities::TaskEntity, include_other_projects: true, update_only: true
        return
      end

      task.update!(
        target_start_date: params[:target_start_date],
        target_due_date: params[:target_due_date]
      )

      comment_text = if params[:target_start_date].present? && params[:target_due_date].present?
                       "Planned date adjusted: #{task.target_start_date.strftime('%d %b')} - #{task.target_due_date.strftime('%d %b')}."
                     else
                       "Planned date reset: #{task_definition.start_date.strftime('%d %b')} - #{task_definition.target_date.strftime('%d %b')}."
                     end

      TaskComment.create(
        task: task,
        user: current_user,
        comment: comment_text,
        content_type: :plan,
        attention_audience: :none,
        recipient: project.student
      )

      present task, with: Entities::TaskEntity, include_other_projects: true, update_only: true
    else
      error!({ error: "You are not permitted to adjust the plan." }, 403)
    end
  end

  desc 'Update the target dates for a task - when date flexibility is allowed'
  params do
    requires :id, type: Integer, desc: 'The project id to locate'
  end
  put '/projects/:id/reset_target_dates' do
    project = Project.find(params[:id])

    # check the user can put this task
    if authorise? current_user, project, :make_submission
      # Check unit allows planned date changes
      unless project.unit.allow_flexible_dates || project.unit.learning_module?
        error!({ error: 'This unit does not allow you to adjust due dates.' }, 403)
      end

      project.tasks.each do |task|
        next if task.target_start_date.nil? && task.target_due_date.nil?

        task.update!(
          target_start_date: nil,
          target_due_date: nil
        )

        next if project.unit.learning_module?

        comment_text = "Planned date reset: #{task.task_definition.start_date.strftime('%d %b')} - #{task.task_definition.target_date.strftime('%d %b')}."
        TaskComment.create(
          task: task,
          user: current_user,
          comment: comment_text,
          content_type: :plan,
          attention_audience: :none,
          recipient: project.student
        )
      end

      present project, with: Entities::ProjectEntity, user: current_user, for_student: true, in_project: true

    else
      error!({ error: "You are not permitted to adjust the plan." }, 403)
    end
  end

  desc 'Request a feedback review (creates an escalation ModeratedTask)'
  params do
    requires :id, type: Integer, desc: 'The project id'
    requires :task_definition_id, type: Integer, desc: 'The id of the task definition for the task to review'
  end
  post '/projects/:id/task_def_id/:task_definition_id/feedback_review' do
    project = Project.find(params[:id])

    unless authorise?(current_user, project, :make_submission)
      error!({ error: 'You do not have permission to request a feedback review for this project.' }, 403)
    end

    if project.escalation_attempts_remaining <= 0
      error!({ error: 'You can not escalate any more tasks.' }, 403)
    end

    task_definition = project.unit.task_definitions.find(params[:task_definition_id])
    task = project.task_for_task_definition(task_definition)

    existing = ModeratedTask.find_by(task: task)

    if existing&.moderation_type == "escalation"
      error!({ error: "A feedback review has already been requested for this task." }, 409)
    end

    existing&.destroy!

    moderated_task = ModeratedTask.create!(
      task: task,
      task_definition: task_definition,
      moderation_type: :escalation,
      state: :open
    )

    unless moderated_task.valid?
      error!({ error: "Failed to request a feedback review for this task" }, 400)
    end

    task.add_feedback_review_request_comment(current_user)

    true
  end

  desc 'Claim a task from the overflow queue'
  params do
    requires :id, type: Integer, desc: 'The project id'
    requires :task_definition_id, type: Integer, desc: 'The id of the task definition for the task to review'
  end
  post '/projects/:id/task_def_id/:task_definition_id/claim_overflow_task' do
    project = Project.find(params[:id])

    unit = project.unit

    my_unit_role = unit.unit_role_for(current_user)
    unless my_unit_role
      error!({ error: "Not a part of this unit" }, 400)
    end

    if my_unit_role.observer_only?
      error!({ error: 'Observer-only staff cannot claim overflow tasks' }, 403)
    end

    unless my_unit_role.can_mark_overflow_tasks?
      error!({ error: "Not allowed to claim task" }, 400)
    end

    task_definition = unit.task_definitions.find(params[:task_definition_id])
    task = project.task_for_task_definition(task_definition)

    task_claim = task.active_overflow_task_claim
    if task_claim
      error!({ error: "This task has already been claimed by another tutor" }, 409)
    end

    claimed_at = Time.zone.now
    original_tutor = task.tutor

    ActiveRecord::Base.transaction do
      task.overflow_task_claim&.destroy!

      OverflowTaskClaim.create!(
        task: task,
        claimed_by_unit_role: my_unit_role
      )

      OverflowTaskClaimLog.create!(
        unit: unit,
        task: task,
        claimed_by_unit_role: my_unit_role,
        claimed_by_user: current_user,
        original_tutor_user: original_tutor,
        student_user: project.student,
        days_awaiting_feedback: task.days_awaiting_feedback(claimed_at),
        claimed_at: claimed_at
      )
    end

    logger.info "Overflow task claim: {\"user_id\": #{current_user.id},\"task_id\": #{task.id}, \"timestamp\": \"#{claimed_at}\", \"original_tutor_user_id\": #{original_tutor ? original_tutor.id : -1}}"

    true
  end

end
