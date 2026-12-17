module Submission
  #
  # Checks shared by the endpoints that accept files towards a submission:
  # the all-at-once submission upload and the per-file working files.
  #
  module SubmissionUploadHelpers
    #
    # Find the task for the request's project and task definition, stopping the request
    # with an error if the current user can't upload files for it. An optional block gets the
    # task definition for further checks before a task record is created for the student.
    #
    def task_open_for_upload!
      project = Project.find(params[:id])
      task_definition = project.unit.task_definitions.find(params[:task_definition_id])

      # check the user can put this task
      unless authorise? current_user, project, :make_submission
        error!({ error: "Not authorised to submit task '#{task_definition.name}'" }, 401)
      end

      if project.unit.learning_module?
        error!({ error: 'Open this task in a teaching unit to submit your work.' }, 403)
      end
      if task_definition.module_task_definition_id? && !project.module_progress_active?
        error!({ error: ModuleTaskSync::READ_ONLY_MESSAGE }, 403)
      end

      if task_definition.staff_managed_task && !authorise?(current_user, project, :assess)
        error!({ error: 'Only teaching staff can upload a submission for this task.' }, 403)
      end

      yield task_definition if block_given?

      task = project.task_for_task_definition(task_definition)

      # Check if user is allowed to submit
      if !authorise?(current_user, project, :assess) && (opening_error = task.submission_not_open_error)
        error!({ error: opening_error }, 403)
      end

      if task.group_task? && !task.group
        error!({ error: "This task requires a group submission. Ensure you are in a group for the unit's #{task_definition.group_set.name}" }, 403)
      end

      if (prerequisite_error = task.unmet_prerequisite_error)
        error!({ error: prerequisite_error }, 409)
      end

      task
    end

    # The status a submission asks for, from the request's trigger parameter, stopping the
    # request when it can't be used for this task.
    def submission_trigger!(task_definition)
      trigger = params[:trigger]&.tr('"\'', '')
      if trigger == 'assess_in_portfolio' && task_definition.module_task?
        error!({ error: 'Learning module tasks cannot be submitted directly for portfolio assessment.' }, 403)
      end

      if params[:skill_claims].present? && trigger != 'ready_for_feedback'
        error!({ error: 'Choose Ready for Feedback to change your skill claims.' }, 422)
      end

      # Older clients omit the trigger for ordinary submissions.
      trigger ||= 'ready_for_feedback'
      unless %w[ready_for_feedback need_help assess_in_portfolio reupload_evidence].include?(trigger)
        error!({ error: 'Unknown submission type.' }, 422)
      end

      trigger
    end

    # The submission's comment, stopping the request if the task needs one and none was given.
    def submission_comment!(task, trigger)
      comment = params[:comment]&.strip
      if task.task_definition.assess_in_portfolio_only && comment.blank? && trigger == 'ready_for_feedback'
        error!({ error: 'Please provide a comment requesting specific feedback on your submission.' }, 422)
      end

      comment
    end

    # Accept the files as the task's submission, with the student's skill claims, adding the
    # comment once the submission has been accepted.
    def accept_submission_files!(task, files, trigger, comment)
      task.with_student_claims(current_user, params[:skill_claims]) do
        task.accept_submission(current_user, files, self, params[:contributions], trigger, params[:alignment_data],
                               accepted_tii_eula: params[:accepted_tii_eula]) do
          task.add_text_comment(current_user, comment) if comment.present?
        end
      end
    end
  end
end
