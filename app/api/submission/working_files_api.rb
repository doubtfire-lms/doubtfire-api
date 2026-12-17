require 'grape'

module Submission
  # Files saved one at a time towards a task's submission. Each file is checked and
  # stored as soon as it is uploaded, and the files stay between submissions.
  class WorkingFilesApi < Grape::API
    helpers SubmissionUploadHelpers
    helpers AuthenticationHelpers
    helpers AuthorisationHelpers
    helpers FileStreamHelper

    before do
      authenticated?
    end

    helpers do
      # The task for the request, when the current user may read its submission files.
      def task_for_reading
        project = Project.find(params[:id])
        task_definition = project.unit.task_definitions.find(params[:task_definition_id])

        unless authorise? current_user, project, :get_submission
          error!({ error: "Not authorised to get task '#{task_definition.name}'" }, 401)
        end

        project.task_for_task_definition(task_definition)
      end

      def working_file_for(task, key)
        working_file = task.working_files.find_by(upload_requirement_key: key)
        error!({ error: "No file has been uploaded for '#{key}'" }, 404) if working_file.nil?
        working_file
      end

      # A marker per upload requirement, the same list submission details returns, so the
      # upload dialog can update its rows after each change.
      def present_required_files(task)
        present :required_files, SubmissionWorkingFile.required_file_markers(task)
      end
    end

    desc 'Download one saved file'
    params do
      requires :key, type: String, desc: 'The upload requirement key, e.g. file0'
    end
    get '/projects/:id/task_def_id/:task_definition_id/working_files/:key' do
      task = task_for_reading
      working_file = working_file_for(task, params[:key])

      path = working_file.stored_path
      error!({ error: "The file for '#{params[:key]}' could not be found" }, 404) if path.nil?

      content_type working_file.content_type.presence || 'application/octet-stream'
      header['Content-Disposition'] = "attachment; filename=#{working_file.original_filename}"
      stream_file path
    end

    desc 'Upload or replace the file for one upload requirement'
    params do
      requires :key, type: String, desc: 'The upload requirement key, e.g. file0'
      requires :file, type: File, desc: 'The file to save'
    end
    put '/projects/:id/task_def_id/:task_definition_id/working_files/:key' do
      task = task_open_for_upload!

      begin
        SubmissionWorkingFile.store!(task: task, key: params[:key], file: params[:file], user: current_user)
      rescue SubmissionWorkingFile::RejectedFile => e
        error!({ error: e.message }, 403)
      end

      present_required_files(task)
    end

    desc 'Fill the saved files from the last submission, for tasks submitted before files were saved on upload'
    post '/projects/:id/task_def_id/:task_definition_id/working_files/from_last_submission' do
      task = task_open_for_upload!
      SubmissionWorkingFile.seed_from_last_submission!(task)

      present_required_files(task)
    end

    desc 'Put back the file as it was last submitted, for one upload requirement'
    params do
      requires :key, type: String, desc: 'The upload requirement key, e.g. file0'
    end
    post '/projects/:id/task_def_id/:task_definition_id/working_files/:key/restore' do
      task = task_open_for_upload!

      begin
        SubmissionWorkingFile.restore_previous!(task: task, key: params[:key])
      rescue SubmissionWorkingFile::RejectedFile => e
        error!({ error: e.message }, 404)
      end

      present_required_files(task)
    end

    desc 'Submit the saved files, changing the task to the requested status'
    params do
      optional :skill_claims, type: JSON, desc: 'Student-selected skill levels and justifications'
      optional :contributions, type: JSON, desc: "Contribution details JSON, eg: [ { project_id: 1, pct:'0.44', pts: 4 }, ... ]"
      optional :alignment_data, type: JSON, desc: "Data for task alignment, eg: [ { ilo_id: 1, rating: 5, rationale: 'Hello' }, ... ]"
      optional :trigger, type: String, desc: 'ready_for_feedback, need_help, assess_in_portfolio or reupload_evidence'
      optional :accepted_tii_eula, type: Boolean, desc: 'Whether or not the user has accepted the TII EULA as part of the submission.'
      optional :comment, type: String, desc: 'Comment to be added together with the submission'
    end
    post '/projects/:id/task_def_id/:task_definition_id/working_files/submit' do
      trigger = nil
      task = task_open_for_upload! { |task_definition| trigger = submission_trigger!(task_definition) }

      missing = SubmissionWorkingFile.missing_requirement_names(task)
      if missing.any?
        error!({ error: "Upload #{missing.to_sentence} before submitting this task." }, 422)
      end

      unreplaced = SubmissionWorkingFile.unreplaced_files_to_fix(task)
      if unreplaced.any?
        error!({ error: "Replace #{unreplaced.to_sentence} before resubmitting based on your tutor's feedback." }, 422)
      end

      # Students who choose skill levels may resubmit to fix only their skill claims.
      if task.fix_and_resubmit? && !task.task_definition.student_skill_selection_enabled? &&
         !SubmissionWorkingFile.changed_since_submission?(task)
        error!({ error: "Replace at least one file before resubmitting based on your tutor's feedback." }, 422)
      end

      comment = submission_comment!(task, trigger)

      begin
        files = SubmissionWorkingFile.submission_files(task)
        accept_submission_files!(task, files, trigger, comment)
      ensure
        SubmissionWorkingFile.close_files(files)
      end

      SubmissionWorkingFile.mark_submitted!(task)

      present task, with: Entities::TaskEntity, update_only: true
    rescue SkillEvidence::InvalidClaim => e
      error!({ error: e.message }, 422)
    end

    desc 'Remove the file for one upload requirement'
    params do
      requires :key, type: String, desc: 'The upload requirement key, e.g. file0'
    end
    delete '/projects/:id/task_def_id/:task_definition_id/working_files/:key' do
      task = task_open_for_upload!
      task.submission_lock_target.with_lock do
        working_file_for(task, params[:key]).destroy!
      end

      present_required_files(task)
    end

    desc 'Remove all the saved files'
    delete '/projects/:id/task_def_id/:task_definition_id/working_files' do
      task = task_open_for_upload!
      task.submission_lock_target.with_lock do
        task.working_files.destroy_all
      end

      present_required_files(task)
    end
  end
end
