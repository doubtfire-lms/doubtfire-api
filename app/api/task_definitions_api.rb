require 'grape'
require 'mime/types'

class TaskDefinitionsApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers
  helpers FileHelper
  helpers MimeCheckHelpers
  helpers Submission::GenerateHelpers
  helpers FileStreamHelper
  helpers SidekiqHelper

  before do
    authenticated?
  end

  helpers do
    def save_task_definition!(task_def)
      changes = params[:task_def][:content_links]
      return task_def.save! if changes.blank?

      unit = task_def.unit
      error!({ error: 'Task content is managed in the learning module' }, 403) if task_def.module_task_definition_id?
      error!({ error: 'Not authorised to manage unit content' }, 403) unless authorise?(current_user, unit, :manage_unit_content)

      TaskDefinition.transaction do
        # Saving first moves existing links if the task abbreviation changed.
        task_def.save!
        changes.each do |change|
          links = unit.unit_content_links.where(context_type: change[:context_type], context_key: task_def.abbreviation)
          if change[:unit_content_site_id].nil?
            links.destroy_all
          else
            site = unit.unit_content_sites.find(change[:unit_content_site_id])
            links.first_or_initialize.update!(unit_content_site: site, route: change[:route].presence || '/')
          end
        end
      end
    end
  end

  desc 'Add a new task definition to the given unit'
  params do
    requires :task_def, type: Hash do
      optional :tutorial_stream_abbr,     type: String,   desc: 'The abbreviation of tutorial stream'
      requires :name,                     type: String,   desc: 'The name of this task def'
      requires :description,              type: String,   desc: 'The description of this task def'
      optional :weighting,                type: Integer,  desc: 'The weighting of this task'
      optional :target_grade,             type: Integer,  desc: 'Minimum grade for task'
      optional :group_set_id,             type: Integer,  desc: 'Related group set'
      optional :preference_group_set_id,  type: Integer,  desc: 'Group set whose preferences complete this task'
      optional :start_date,               type: Date,     desc: 'The date when the task should be started'
      optional :target_date,              type: Date,     desc: 'The date when the task is due'
      optional :due_date,                 type: Date,     desc: 'The deadline date'
      requires :abbreviation,             type: String,   desc: 'The abbreviation of the task'
      requires :restrict_status_updates,  type: Boolean,  desc: 'Restrict updating of the status to staff'
      optional :staff_managed_task,       type: Boolean,  desc: 'Only staff can upload submissions and change task status'
      optional :allow_student_skill_selection, type: Boolean, desc: 'Allow students to justify their own skill claims'
      optional :upload_requirements,      type: String,   desc: 'Task file upload requirements'
      requires :plagiarism_warn_pct,      type: Integer,  desc: 'The percent at which to record and warn about plagiarism'
      optional :is_graded,                type: Boolean,  desc: 'Whether or not this task definition is a graded task'
      requires :max_quality_pts,          type: Integer,  desc: 'A range for quality points when quality is assessed'
      optional :assessment_enabled,       type: Boolean,  desc: 'Enable or disable assessment'
      optional :overseer_image_id,        type: Integer,  desc: 'The id of the Docker image for overseer'
      optional :similarity_language,      type: String,   desc: 'The language to use for code similarity checks'
      optional :scorm_enabled,            type: Boolean,  desc: 'Whether SCORM assessment is enabled for this task'
      optional :scorm_allow_review,       type: Boolean,  desc: 'Whether a student is allowed to review their completed test attempts'
      optional :scorm_bypass_test,        type: Boolean,  desc: 'Whether a student is allowed to upload files before passing SCORM test'
      optional :scorm_time_delay_enabled, type: Boolean,  desc: 'Whether there is an incremental time delay between SCORM test attempts'
      optional :scorm_attempt_limit,      type: Integer,  desc: 'The number of times a SCORM test can be attempted'
      optional :assess_in_portfolio_only, type: Boolean,  desc: 'Whether a task can only be signed off during portfolio assessment'
      optional :requires_discussion,      type: Boolean,  desc: 'Whether task must be discussed in class before it can be signed off as complete'
      optional :use_resources_for_jplag_base_code, type: Boolean, desc: 'Include the common base code from task resources for JPlag comparisons'
      optional :lock_assessments_to_tutorial_stream, type: Boolean, desc: 'Only allow tutors in this tutorial stream to assess this task'
      optional :submission_opens_on, type: Date, desc: 'The date when the task can accept submissions'
      optional :content_links, type: Array do
        requires :context_type, type: String, values: %w[task_definition task_definition_resource], allow_blank: false
        requires :unit_content_site_id, type: Integer, desc: 'Set to null to use the uploaded file'
        optional :route, type: String
      end
    end
  end
  post '/units/:unit_id/task_definitions/' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :add_task_def
      error!({ error: 'Not authorised to create a task definition of this unit' }, 403)
    end

    task_params = ActionController::Parameters.new(params)
                                              .require(:task_def)
                                              .permit(
                                                :name,
                                                :description,
                                                :weighting,
                                                :target_grade,
                                                :start_date,
                                                :target_date,
                                                :due_date,
                                                :abbreviation,
                                                :restrict_status_updates,
                                                :staff_managed_task,
                                                :allow_student_skill_selection,
                                                :plagiarism_warn_pct,
                                                :scorm_enabled,
                                                :scorm_allow_review,
                                                :scorm_bypass_test,
                                                :scorm_time_delay_enabled,
                                                :scorm_attempt_limit,
                                                :is_graded,
                                                :max_quality_pts,
                                                :assessment_enabled,
                                                :overseer_image_id,
                                                :similarity_language,
                                                :assess_in_portfolio_only,
                                                :requires_discussion,
                                                :upload_requirements,
                                                :unit_id,
                                                :use_resources_for_jplag_base_code,
                                                :lock_assessments_to_tutorial_stream,
                                                :submission_opens_on,
                                                :preference_group_set_id
                                              )

    task_params[:unit_id] = unit.id
    task_params[:upload_requirements] = params[:task_def][:upload_requirements].present? ? JSON.parse(params[:task_def][:upload_requirements]) : []

    unless unit.learning_module? || unit.grade_value?(task_params[:target_grade])
      error!({ error: 'Target grade is not enabled for this unit' }, 422)
    end

    task_def = TaskDefinition.new(task_params)

    # Set the tutorial stream
    tutorial_stream_abbr = params[:task_def][:tutorial_stream_abbr]
    unless unit.learning_module? || tutorial_stream_abbr.nil?
      tutorial_stream = unit.tutorial_streams.find_by!(abbreviation: tutorial_stream_abbr)
      task_def.tutorial_stream = tutorial_stream
    end

    #
    # Link in group set if specified
    #
    if !unit.learning_module? && params[:task_def][:group_set_id] && params[:task_def][:group_set_id] >= 0
      gs = GroupSet.find(params[:task_def][:group_set_id])
      task_def.group_set = gs if gs.unit == unit
    end

    save_task_definition!(task_def)

    present task_def, with: Entities::TaskDefinitionEntity, include_task_config: true
  end

  desc 'Edits the given task definition'
  params do
    requires :id, type: Integer, desc: 'The task id to edit'
    requires :task_def, type: Hash do
      optional :tutorial_stream_abbr,     type: String,   desc: 'The abbreviation of the tutorial stream'
      optional :name,                     type: String,   desc: 'The name of this task def'
      optional :description,              type: String,   desc: 'The description of this task def'
      optional :weighting,                type: Integer,  desc: 'The weighting of this task'
      optional :target_grade,             type: Integer,  desc: 'Target grade for task'
      optional :group_set_id,             type: Integer,  desc: 'Related group set'
      optional :preference_group_set_id,  type: Integer,  desc: 'Group set whose preferences complete this task'
      optional :start_date,               type: Date,     desc: 'The date when the task should be started'
      optional :target_date,              type: Date,     desc: 'The date when the task is due'
      optional :due_date,                 type: Date,     desc: 'The deadline date'
      optional :abbreviation,             type: String,   desc: 'The abbreviation of the task'
      optional :restrict_status_updates,  type: Boolean,  desc: 'Restrict updating of the status to staff'
      optional :staff_managed_task,       type: Boolean,  desc: 'Only staff can upload submissions and change task status'
      optional :allow_student_skill_selection, type: Boolean, desc: 'Allow students to justify their own skill claims'
      optional :upload_requirements,      type: String,   desc: 'Task file upload requirements'
      optional :plagiarism_warn_pct,      type: Integer,  desc: 'The percent at which to record and warn about plagiarism'
      optional :scorm_enabled,            type: Boolean,  desc: 'Whether or not SCORM test assessment is enabled for this task'
      optional :scorm_allow_review,       type: Boolean,  desc: 'Whether a student is allowed to review their completed test attempts'
      optional :scorm_bypass_test,        type: Boolean,  desc: 'Whether a student is allowed to upload files before passing SCORM test'
      optional :scorm_time_delay_enabled, type: Boolean,  desc: 'Whether or not there is an incremental time delay between SCORM test attempts'
      optional :scorm_attempt_limit,      type: Integer,  desc: 'The number of times a SCORM test can be attempted'
      optional :is_graded,                type: Boolean,  desc: 'Whether or not this task definition is a graded task'
      optional :max_quality_pts,          type: Integer,  desc: 'A range for quality points when quality is assessed'
      optional :assessment_enabled,       type: Boolean,  desc: 'Enable or disable assessment'
      optional :overseer_image_id,        type: Integer,  desc: 'The id of the Docker image name for overseer'
      optional :similarity_language,      type: String,   desc: 'The language to use for code similarity checks'
      optional :assess_in_portfolio_only, type: Boolean,  desc: 'Whether a task can only be signed off during portfolio assessment'
      optional :requires_discussion,      type: Boolean,  desc: 'Whether task must be discussed in class before it can be signed off as complete'
      optional :use_resources_for_jplag_base_code, type: Boolean, desc: 'Include the common base code from task resources for JPlag comparisons'
      optional :lock_assessments_to_tutorial_stream, type: Boolean, desc: 'Only allow tutors in this tutorial stream to assess this task'
      optional :grade_due_dates, type: Array do
        optional :target_grade, type: Integer
        optional :target_due_date, type: Date
        optional :start_date, type: Date
      end
      optional :submission_opens_on, type: Date, desc: 'The date when the task can accept submissions'
      optional :content_links, type: Array do
        requires :context_type, type: String, values: %w[task_definition task_definition_resource], allow_blank: false
        requires :unit_content_site_id, type: Integer, desc: 'Set to null to use the uploaded file'
        optional :route, type: String
      end
    end
  end
  put '/units/:unit_id/task_definitions/:id' do
    unit = Unit.find(params[:unit_id])
    task_def = unit.task_definitions.find(params[:id])

    unless authorise? current_user, task_def.unit, :add_task_def
      error!({ error: 'Not authorised to create a task definition of this unit' }, 403)
    end

    # A grade override can be the only field in the request.
    grade_due_date_rows = params[:task_def][:grade_due_dates]

    task_params = ActionController::Parameters.new(params)
                                              .require(:task_def)
                                              .except(:grade_due_dates)
                                              .permit(
                                                :name,
                                                :description,
                                                :weighting,
                                                :target_grade,
                                                :start_date,
                                                :target_date,
                                                :due_date,
                                                :abbreviation,
                                                :restrict_status_updates,
                                                :staff_managed_task,
                                                :allow_student_skill_selection,
                                                :plagiarism_warn_pct,
                                                :scorm_enabled,
                                                :scorm_allow_review,
                                                :scorm_bypass_test,
                                                :scorm_time_delay_enabled,
                                                :scorm_attempt_limit,
                                                :is_graded,
                                                :max_quality_pts,
                                                :assessment_enabled,
                                                :overseer_image_id,
                                                :similarity_language,
                                                :assess_in_portfolio_only,
                                                :requires_discussion,
                                                :upload_requirements,
                                                :use_resources_for_jplag_base_code,
                                                :lock_assessments_to_tutorial_stream,
                                                :submission_opens_on,
                                                :preference_group_set_id
                                              )

    if params[:task_def][:upload_requirements].present?
      upload_reqs = JSON.parse(params[:task_def][:upload_requirements])
      task_params[:upload_requirements] = upload_reqs

      # Ensure we permit all of the passed in upload requirements
      if task_params[:upload_requirements].is_a? Array
        # Force permit - the model validates the details
        task_params[:upload_requirements].each(&:permit!)
      end

      # Ensure changes to a TD defined as a 'draft task definition' are validated
      if unit.draft_task_definition_id == params[:id] && (upload_reqs.length != 1 || upload_reqs[0]['type'] != 'document')
        error!({ error: 'Task is marked as the draft learning summary. A draft learning summary task can only contain a single document upload.' }, 403)
      end
    end

    if !unit.learning_module? && task_params.key?(:target_grade) && !unit.grade_value?(task_params[:target_grade])
      error!({ error: 'Target grade is not enabled for this unit' }, 422)
    end

    if task_def.module_task_definition
      task_params = task_params.slice(
        :weighting, :target_grade, :start_date, :target_date, :due_date, :submission_opens_on, :allow_student_skill_selection, :assess_in_portfolio_only
      )
    end

    task_def.assign_attributes(task_params)
    save_task_definition!(task_def)

    # Set the tutorial stream
    tutorial_stream_abbr = params[:task_def][:tutorial_stream_abbr]
    unless unit.learning_module? || tutorial_stream_abbr.nil?
      tutorial_stream = task_def.unit.tutorial_streams.find_by!(abbreviation: tutorial_stream_abbr)
      task_def.tutorial_stream = tutorial_stream
      task_def.save!
    end

    #
    # Link in group set if specified
    #
    if params[:task_def][:group_set_id] && !task_def.module_task_definition
      if params[:task_def][:group_set_id] >= 0
        gs = GroupSet.find(params[:task_def][:group_set_id])
        if gs.unit == task_def.unit
          task_def.group_set = gs
          task_def.save!
        end
      else
        task_def.group_set = nil
        task_def.save!
      end
    end

    if !unit.learning_module? && grade_due_date_rows.present?
      unless unit.allow_flexible_dates
        error!({ error: 'This unit must have Allow Flexible Dates enabled to modify target dates per grade' }, 403)
      end

      grade_due_date_rows.each do |row_params|
        target_grade = row_params[:target_grade] || row_params['target_grade']
        next if target_grade.to_i.zero?

        unless unit.grade_value?(target_grade)
          error!({ error: "Target grade #{target_grade} is not enabled for this unit" }, 422)
        end

        target_due_date = row_params[:target_due_date] || row_params['target_due_date']
        start_date = row_params[:start_date] || row_params['start_date']
        row = TaskDefinitionGradeDueDate.find_or_initialize_by(
          task_definition: task_def,
          target_grade: target_grade
        )

        if target_due_date.blank? && start_date.blank?
          row.destroy if row.persisted?
        else
          row.update!(target_due_date: target_due_date, start_date: start_date)
        end
      end
    end

    present task_def, with: Entities::TaskDefinitionEntity, include_task_config: true
  end

  desc 'Upload CSV of task definitions to the provided unit'
  params do
    requires :file, type: File, desc: 'CSV upload file.'
    requires :unit_id, type: Integer, desc: 'The unit to upload tasks to'
  end
  post '/csv/task_definitions' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :upload_csv
      error!({ error: 'Not authorised to upload CSV of tasks' }, 403)
    end
    error!({ error: 'A learning module cannot import tasks' }, 422) if unit.learning_module?

    if params[:file].blank?
      error!({ error: 'No file uploaded' }, 403)
    end

    path = params[:file][:tempfile].path

    # check mime is correct before uploading
    ensure_csv!(path)

    # Actually import...
    unit.import_tasks_from_csv(File.new(path))
  end

  desc 'Download CSV of all task definitions for the given unit'
  params do
    requires :unit_id, type: Integer, desc: 'The unit to download tasks from'
  end
  get '/csv/task_definitions' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :download_unit_csv
      error!({ error: 'Not authorised to download CSV of tasks' }, 403)
    end

    content_type 'application/octet-stream'
    header['Content-Disposition'] = "attachment; filename=#{unit.code}-Tasks.csv"
    header['Access-Control-Expose-Headers'] = 'Content-Disposition'
    env['api.format'] = :binary
    unit.task_definitions_csv
  end

  desc 'Delete a task definition'
  delete '/units/:unit_id/task_definitions/:id' do
    task_def = TaskDefinition.find_by!(id: params[:id], unit_id: params[:unit_id])

    unless authorise? current_user, task_def.unit, :add_task_def
      error!({ error: 'Not authorised to delete a task definition of this unit' }, 403)
    end

    if task_def.module_task_definition_id?
      task_def.unit.with_lock(requires_new: true) do
        if BackfillModuleTasksJob.pending?(task_def.unit_id, task_def.module_task_definition_id)
          error!({ error: 'This module task is already being updated. Try again when its job finishes.' }, 409)
        end

        task_def.lock!
        if task_def.module_work_pending?
          error!({ error: 'A submission is still being processed for this module task. Try again when it finishes.' }, 409)
        end

        task_def.destroy!
        ActiveRecord.after_all_transactions_commit { RefreshUnitProjectTaskStatsJob.perform_async(task_def.unit_id) }
      end
    else
      task_def.destroy
    end
    error!({ error: task_def.errors.full_messages.last }, 403) unless task_def.destroyed?
    true
  rescue ActiveRecord::RecordNotDestroyed => e
    error!({ error: task_def.errors.full_messages.last || e.message }, 403)
  end

  desc 'Upload the task sheet for a given task'
  params do
    requires :unit_id, type: Integer, desc: 'The related unit'
    requires :task_def_id, type: Integer, desc: 'The related task definition'
    requires :file, type: File, desc: 'The task sheet pdf'
  end
  post '/units/:unit_id/task_definitions/:task_def_id/task_sheet' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :add_task_def
      error!({ error: 'Not authorised to upload tasks of unit' }, 403)
    end

    task_def = unit.task_definitions.find(params[:task_def_id])
    error!({ error: 'Shared task files are managed on the learning module' }, 403) if task_def.module_task_definition

    file = params[:file]

    file_result = FileHelper.accept_file(file, 'task sheet', 'document')
    unless file_result[:accepted]
      error!({ error: "'#{file[:name]}' is not an acceptable format: #{file_result[:msg]}" }, 403)
    end

    # Actually import...
    task_def.add_task_sheet(file[:tempfile].path)
    true
  end

  desc 'Get the project for your existing module Overseer test submission'
  get '/units/:unit_id/task_definitions/:task_def_id/test_overseer_assessment' do
    unit = Unit.find(params[:unit_id])
    unless unit.learning_module? && authorise?(current_user, unit, :perform_overseer_assessment_test)
      error!({ error: 'Not authorised to test overseer assessment of tasks of this unit' }, 403)
    end

    task_definition = unit.task_definitions.find(params[:task_def_id])
    project = unit.projects.find_by(user: current_user)
    task = project&.tasks&.find_by(task_definition: task_definition)
    { project_id: task&.project_id }
  end

  desc 'Test overseer assessment for a given task'
  params do
    requires :unit_id, type: Integer, desc: 'The related unit'
    requires :task_def_id, type: Integer, desc: 'The related task definition'
    optional :file0, type: Rack::Multipart::UploadedFile, desc: 'file 0.'
    optional :file1, type: Rack::Multipart::UploadedFile, desc: 'file 1.'
    # This API accepts more than 2 files, file0 and file1 are just examples.
  end
  post '/units/:unit_id/task_definitions/:task_def_id/test_overseer_assessment' do
    logger.info '********* - Starting overseer test'
    return 'Overseer is not enabled' if !Doubtfire::Application.config.overseer_enabled

    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :perform_overseer_assessment_test
      error!({ error: 'Not authorised to test overseer assessment of tasks of this unit' }, 403)
    end

    task_definition = unit.task_definitions.find(params[:task_def_id])

    project = if unit.learning_module?
                Project.for_module_student!(unit, current_user)
              else
                unit.projects.find_by(user: current_user) || unit.enrol_student(current_user, Campus.first)
              end

    task = project.task_for_task_definition(task_definition)

    upload_reqs = task.upload_requirements

    # Copy files to be PDFed
    task.accept_submission(current_user, scoop_files(params, upload_reqs), self, nil, 'ready_for_feedback', nil, accepted_tii_eula: false, test_submission: true)

    # logger.info '********* - about to perform overseer submission'
    # overseer_assessment = OverseerAssessment.create_for(task)
    # if overseer_assessment.present?
    #   overseer_assessment.send_to_overseer

    #   logger.info "Overseer assessment for task_def_id: #{task_definition.id} task_id: #{task.id} was performed"
    # else
    #   logger.info "Overseer assessment for task_def_id: #{task_definition.id} task_id: #{task.id} was not performed"
    # end

    # todo: Do we  need to return additional details here? e.g. the comment, and project?
    present task, with: Entities::TaskEntity, include_other_projects: true, update_only: true
  end

  desc 'Remove the task sheet for a given task'
  params do
    requires :unit_id, type: Integer, desc: 'The related unit'
    requires :task_def_id, type: Integer, desc: 'The related task definition'
  end
  delete '/units/:unit_id/task_definitions/:task_def_id/task_sheet' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :add_task_def
      error!({ error: 'Not authorised to remove task sheets of unit' }, 403)
    end

    task_def = unit.task_definitions.find(params[:task_def_id])
    error!({ error: 'Shared task files are managed on the learning module' }, 403) if task_def.module_task_definition

    # Actually delete...
    task_def.remove_task_sheet()
    true
  end

  desc 'Upload the task resources for a given task'
  params do
    requires :unit_id, type: Integer, desc: 'The related unit'
    requires :task_def_id, type: Integer, desc: 'The related task definition'
    requires :file, type: File, desc: 'The task resources zip'
  end
  post '/units/:unit_id/task_definitions/:task_def_id/task_resources' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :add_task_def
      error!({ error: 'Not authorised to upload tasks of unit' }, 403)
    end

    task_def = unit.task_definitions.find(params[:task_def_id])
    error!({ error: 'Shared task files are managed on the learning module' }, 403) if task_def.module_task_definition

    if params[:file].blank?
      error!({ error: 'No file uploaded' }, 403)
    end

    file_path = params[:file][:tempfile].path

    check_mime_against_list! file_path, 'zip', ['application/zip', 'multipart/x-gzip', 'multipart/x-zip', 'application/x-gzip', 'application/octet-stream']

    # Actually import...
    task_def.add_task_resources(file_path, copy: false)
    true
  end

  desc 'Remove the task resources for a given task'
  params do
    requires :unit_id, type: Integer, desc: 'The related unit'
    requires :task_def_id, type: Integer, desc: 'The related task definition'
  end
  delete '/units/:unit_id/task_definitions/:task_def_id/task_resources' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :add_task_def
      error!({ error: 'Not authorised to remove task resources of unit' }, 403)
    end

    task_def = unit.task_definitions.find(params[:task_def_id])
    error!({ error: 'Shared task files are managed on the learning module' }, 403) if task_def.module_task_definition

    # Actually remove...
    task_def.remove_task_resources
    true
  end

  desc 'Upload the task assessment resources for a given task'
  params do
    requires :unit_id, type: Integer, desc: 'The related unit'
    requires :task_def_id, type: Integer, desc: 'The related task definition'
    requires :file, type: Rack::Multipart::UploadedFile, desc: 'The task assessment resources zip'
  end
  post '/units/:unit_id/task_definitions/:task_def_id/task_assessment_resources' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :add_task_def
      error!({ error: 'Not authorised to upload task assessment resources of unit' }, 403)
    end

    task_def = unit.task_definitions.find(params[:task_def_id])
    error!({ error: 'Shared task files are managed on the learning module' }, 403) if task_def.module_task_definition

    file_path = params[:file][:tempfile].path

    check_mime_against_list! file_path, 'zip', ['application/zip', 'multipart/x-gzip', 'multipart/x-zip', 'application/x-gzip', 'application/octet-stream']

    # Actually import...
    task_def.add_task_assessment_resources(file_path)
    task_def.overseer_resource_files
  end

  desc 'Remove the task assessment resources for a given task'
  params do
    requires :unit_id, type: Integer, desc: 'The related unit'
    requires :task_def_id, type: Integer, desc: 'The related task definition'
  end
  delete '/units/:unit_id/task_definitions/:task_def_id/task_assessment_resources' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :add_task_def
      error!({ error: 'Not authorised to remove task assessment resources of unit' }, 403)
    end

    task_def = unit.task_definitions.find(params[:task_def_id])
    error!({ error: 'Shared task files are managed on the learning module' }, 403) if task_def.module_task_definition

    # Actually remove...
    task_def.remove_task_assessment_resources
    true
  end

  desc 'Upload a zip file containing the task pdfs for a given task'
  params do
    requires :unit_id, type: Integer, desc: 'The unit to upload tasks for'
    requires :file, type: File, desc: 'batch file upload'
  end
  post '/units/:unit_id/task_definitions/task_pdfs' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :add_task_def
      error!({ error: 'Not authorised to upload tasks of unit' }, 403)
    end

    if params[:file].blank?
      error!({ error: 'No file uploaded' }, 403)
    end

    file = params[:file][:tempfile].path

    check_mime_against_list! file, 'zip', ['application/zip', 'multipart/x-gzip', 'multipart/x-zip', 'application/x-gzip', 'application/octet-stream']

    # Actually import...
    unit.import_task_files_from_zip file
  end

  desc 'Download the tasks related to a task definition'
  params do
    requires :unit_id, type: Integer, desc: 'The unit containing the task definition'
    requires :task_def_id, type: Integer, desc: "The task definition's id"
  end
  get '/units/:unit_id/task_definitions/:task_def_id/tasks' do
    unit = Unit.find(params[:unit_id])
    unless authorise? current_user, unit, :get_students
      error!({ error: 'Not authorised to access tasks for this unit' }, 403)
    end

    # Which task definition is this for
    task_def = unit.task_definitions.find(params[:task_def_id])

    # What stream does this relate to?
    stream = task_def.tutorial_stream

    subquery = unit
               .tutorial_enrolments
               .joins(:tutorial)
               .where('tutorials.tutorial_stream_id = :sid OR tutorials.tutorial_stream_id IS NULL', sid: stream.presence&.id)
               .select('tutorials.tutorial_stream_id as tutorial_stream_id', 'tutorials.id as tutorial_id', 'project_id').to_sql

    result = unit.student_tasks
                 .joins(:project)
                 .joins(:task_status)
                 .joins("LEFT JOIN task_comments ON #{TaskComment.placement_join_condition} AND task_comments.type IN ('ExtensionComment', 'SubmissionComment')")
                 .joins("LEFT OUTER JOIN (#{subquery}) as sq ON sq.project_id = projects.id")
                 .joins('LEFT OUTER JOIN task_similarities ON tasks.id = task_similarities.task_id')
                 .joins("LEFT JOIN task_pins ON task_pins.task_id = tasks.id AND task_pins.user_id = #{current_user.id}")
                 .select(
                   'sq.tutorial_stream_id as tutorial_stream_id',
                   'sq.tutorial_id as tutorial_id',
                   'project_id',
                   'tasks.id as id',
                   'task_definition_id',
                   'task_statuses.id as status_id',
                   'completion_date',
                   'times_assessed',
                   'submission_date',
                   'grade',
                   'quality_pts',
                   "SUM(case when task_comments.date_extension_assessed IS NULL AND task_comments.type = 'ExtensionComment' AND NOT task_comments.id IS NULL THEN 1 ELSE 0 END) > 0 as has_extensions",
                   "SUM(case when task_comments.submission_assessed_at IS NULL AND task_comments.type = 'SubmissionComment' AND NOT task_comments.id IS NULL THEN 1 ELSE 0 END) > 0 as has_submission_requests",
                   'SUM(case when task_similarities.flagged then 1 else 0 end) as similar_to_count',
                   'COUNT(distinct task_pins.task_id) != 0 as pinned'
                 )
                 .where('task_definition_id = :id', id: params[:task_def_id])
                 .group(
                   'sq.tutorial_id',
                   'sq.tutorial_stream_id',
                   'task_statuses.id',
                   'project_id',
                   'tasks.id',
                   'task_definition_id',
                   'status_id',
                   'completion_date',
                   'times_assessed',
                   'submission_date',
                   'grade',
                   'quality_pts'
                 )
                 .map do |t|
      {
        project_id: t.project_id,
        id: t.id,
        task_definition_id: t.task_definition_id,
        tutorial_id: t.tutorial_id,
        tutorial_stream_id: t.tutorial_stream_id,
        status: TaskStatus.id_to_key(t.status_id),
        completion_date: t.completion_date,
        submission_date: t.submission_date,
        times_assessed: t.times_assessed,
        similarity_flag: t.similar_to_count > 0,
        grade: t.grade,
        quality_pts: t.quality_pts,
        has_extensions: t.has_extensions,
        has_submission_requests: t.has_submission_requests,
        pinned: t.pinned
      }
    end

    present result, with: Grape::Presenters::Presenter
  end

  desc 'Download the task sheet containing the details related to performing that task'
  params do
    requires :unit_id, type: Integer, desc: 'The unit to upload tasks for'
    requires :task_def_id, type: Integer, desc: 'The task definition to get the pdf of'
    optional :as_attachment, type: Boolean, desc: 'Whether or not to download file as attachment. Default is false.'
  end
  get '/units/:unit_id/task_definitions/:task_def_id/task_pdf' do
    unit = Unit.find(params[:unit_id])
    task_def = unit.task_definitions.find(params[:task_def_id])

    unless authorise? current_user, unit, :get_unit
      error!({ error: 'Not authorised to download task details of unit' }, 403)
    end

    if task_def.has_task_sheet?
      path = task_def.task_sheet
      filename = "#{task_def.unit.code}-#{task_def.abbreviation}.pdf"
    else
      path = Rails.root.join('public/resources/FileNotFound.pdf')
      filename = 'FileNotFound.pdf'
    end

    if params[:as_attachment]
      header['Content-Disposition'] = "attachment; filename=#{filename}"
    end

    content_type 'application/pdf'
    stream_file path
  end

  desc 'Download the task resources'
  params do
    requires :unit_id, type: Integer, desc: 'The unit to upload tasks for'
    requires :task_def_id, type: Integer, desc: 'The task definition to get the pdf of'
  end
  get '/units/:unit_id/task_definitions/:task_def_id/task_resources' do
    unit = Unit.find(params[:unit_id])
    task_def = unit.task_definitions.find(params[:task_def_id])

    unless authorise? current_user, unit, :get_unit
      error!({ error: 'Not authorised to download task details of unit' }, 403)
    end

    resource = task_def.linked_task_resource

    if resource
      path = resource[:path]
      filename = File.basename(resource[:filename]).gsub(/[\r\n"]/, '_')
      content_type MIME::Types.type_for(filename).first&.content_type || 'application/octet-stream'
      header['Content-Disposition'] = "attachment; filename=\"#{filename}\""
    elsif task_def.has_uploaded_task_resources?
      path = task_def.task_resources
      content_type 'application/octet-stream'
      header['Content-Disposition'] = "attachment; filename=#{task_def.abbreviation}-resources.zip"
    else
      path = Rails.root.join('public/resources/FileNotFound.pdf')
      content_type 'application/pdf'
      header['Content-Disposition'] = 'attachment; filename=FileNotFound.pdf'
    end

    stream_file path
  end

  desc 'Download the task assessment resources'
  params do
    requires :unit_id, type: Integer, desc: 'The unit to upload tasks for'
    requires :task_def_id, type: Integer, desc: 'The task definition to get the assessment resources of'
  end
  get '/units/:unit_id/task_definitions/:task_def_id/task_assessment_resources' do
    unit = Unit.find(params[:unit_id])
    task_def = unit.task_definitions.find(params[:task_def_id])

    unless authorise? current_user, unit, :add_task_def
      error!({ error: 'Not authorised to download task details of unit' }, 403)
    end

    if task_def.has_task_assessment_resources?
      path = task_def.task_assessment_resources
      content_type 'application/octet-stream'
      header['Content-Disposition'] = "attachment; filename=#{task_def.abbreviation}-assessment-resources.zip"
    else
      path = Rails.root.join('public/resources/FileNotFound.pdf')
      content_type 'application/pdf'
      header['Content-Disposition'] = 'attachment; filename=FileNotFound.pdf'
    end

    stream_file path
  end

  desc 'Upload the SCORM container (zip file) for a task'
  params do
    requires :unit_id, type: Integer, desc: 'The related unit'
    requires :task_def_id, type: Integer, desc: 'The related task definition'
    requires :file, type: File, desc: 'The SCORM data container'
  end
  post '/units/:unit_id/task_definitions/:task_def_id/scorm_data' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :add_task_def
      error!({ error: 'Not authorised to upload SCORM data for the unit' }, 403)
    end

    task_def = unit.task_definitions.find(params[:task_def_id])
    error!({ error: 'Shared task files are managed on the learning module' }, 403) if task_def.module_task_definition

    if params[:file].blank?
      error!({ error: "No file uploaded" }, 403)
    end

    file_path = params[:file][:tempfile].path

    check_mime_against_list! file_path, 'zip', ['application/zip', 'multipart/x-gzip', 'multipart/x-zip', 'application/x-gzip', 'application/octet-stream']

    # Actually import...
    task_def.add_scorm_data(file_path)
    true
  end

  desc 'Download the SCORM test data'
  params do
    requires :unit_id, type: Integer, desc: 'The unit to modify tasks for'
    requires :task_def_id, type: Integer, desc: 'The task definition to get the SCORM test data of'
  end
  get '/units/:unit_id/task_definitions/:task_def_id/scorm_data' do
    unit = Unit.find(params[:unit_id])
    task_def = unit.task_definitions.find(params[:task_def_id])

    unless authorise? current_user, unit, :get_unit
      error!({ error: 'Not authorised to download task details of unit' }, 403)
    end

    if task_def.has_scorm_data?
      path = task_def.task_scorm_data
      content_type 'application/octet-stream'
      header['Content-Disposition'] = "attachment; filename=#{task_def.abbreviation}-scorm.zip"
    else
      path = Rails.root.join('public/resources/FileNotFound.pdf')
      content_type 'application/pdf'
      header['Content-Disposition'] = 'attachment; filename=FileNotFound.pdf'
    end
    header['Access-Control-Expose-Headers'] = 'Content-Disposition'

    env['api.format'] = :binary
    File.read(path)
  end

  desc 'Remove the SCORM test data for a given task'
  params do
    requires :unit_id, type: Integer, desc: 'The related unit'
    requires :task_def_id, type: Integer, desc: 'The related task definition'
  end
  delete '/units/:unit_id/task_definitions/:task_def_id/scorm_data' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :add_task_def
      error!({ error: 'Not authorised to remove task SCORM data of unit' }, 403)
    end

    task_def = unit.task_definitions.find(params[:task_def_id])
    error!({ error: 'Shared task files are managed on the learning module' }, 403) if task_def.module_task_definition

    # Actually remove...
    task_def.remove_scorm_data
    true
  end

  desc 'Download the JPLAG report for a given task'
  params do
    requires :unit_id, type: Integer, desc: 'The unit to download JPLAG report for'
    requires :task_def_id, type: Integer, desc: 'The task definition to get the JPLAG report of'
  end
  get '/units/:unit_id/task_definitions/:task_def_id/jplag_report' do
    unit = Unit.find(params[:unit_id])
    task_def = unit.task_definitions.find(params[:task_def_id])
    unless authorise? current_user, unit, :download_jplag_report
      error!({ error: 'Not authorised to download JPLAG reports of unit' }, 403)
    end
    logger.debug "This is the has_jplag_report? #{task_def.has_jplag_report?}"
    if task_def.has_jplag_report?
      path = FileHelper.task_jplag_report_path(unit, task_def)
      header['Content-Disposition'] = "attachment; filename=#{unit.code}-#{task_def.abbreviation}-jplag-report.jplag"
    else
      path = Rails.root.join("public/resources/FileNotFound.pdf")
      content_type 'application/pdf'
      header['Content-Disposition'] = 'attachment; filename=FileNotFound.pdf'
    end
    header['Access-Control-Expose-Headers'] = 'Content-Disposition'
    content_type 'application/octet-stream'
    stream_file path
  end

  desc 'Get hasJplagReport boolean for a given task'
  params do
    requires :unit_id, type: Integer, desc: 'The unit to get JPLAG report for'
    requires :task_def_id, type: Integer, desc: 'The task definition to get the JPLAG report of'
  end
  get '/units/:unit_id/task_definitions/:task_def_id/has_jplag_report' do
    unit = Unit.find(params[:unit_id])
    task_def = unit.task_definitions.find(params[:task_def_id])

    unless authorise? current_user, unit, :download_jplag_report
      error!({ error: 'Not authorised to download JPLAG reports of unit' }, 403)
    end

    task_def.has_jplag_report?
  end

  # Create task definition prerequsite
  desc 'Create new task definition prerequisite'
  params do
    requires :unit_id, type: Integer, desc: 'The unit that has the task definition'
    requires :task_def_id, type: Integer, desc: 'The task definition to add the prerequisite to'
    requires :prerequisite_id, type: Integer, desc: 'The prerequisite task definition'
  end
  post '/units/:unit_id/task_definitions/:task_def_id/prerequisites' do
    unit = Unit.find(params[:unit_id])
    task_def = unit.task_definitions.find(params[:task_def_id])
    error!({ error: 'Module task prerequisites are managed on the module definition' }, 403) if task_def.module_task_definition
    task_prerequisite = unit.task_definitions.find(params[:prerequisite_id])

    unless authorise? current_user, task_def, :create_task_prerequisite
      error!({ error: 'Not authorised to add task prerequisite' }, 403)
    end

    prereq = TaskPrerequisite.create!(
      task_definition: task_def,
      prerequisite: task_prerequisite,
      task_status_id: TaskStatus.complete.id
    )

    present prereq, with: Entities::TaskPrerequisiteEntity
  end

  # Create task definition prerequsite
  desc 'Update a task prerequisite'
  params do
    requires :unit_id, type: Integer, desc: 'The unit that has the task definition'
    requires :task_def_id, type: Integer, desc: 'The task definition to add the prerequisite to'
    requires :prerequisite_id, type: Integer, desc: 'The prerequisite task definition'
    requires :task_status_required, type: String, desc: "ID of the task status required to mark the prerequisite as complete"
  end
  put '/units/:unit_id/task_definitions/:task_def_id/prerequisites/:prerequisite_id' do
    unit = Unit.find(params[:unit_id])
    task_def = unit.task_definitions.find(params[:task_def_id])
    error!({ error: 'Module task prerequisites are managed on the module definition' }, 403) if task_def.module_task_definition

    unless authorise? current_user, task_def, :create_task_prerequisite
      error!({ error: 'Not authorised to add task prerequisite' }, 403)
    end

    prereq = TaskPrerequisite.find_by(id: params[:prerequisite_id], task_definition: task_def)

    unless authorise? current_user, prereq.prerequisite, :create_task_prerequisite
      error!({ error: 'Not authorised to add task prerequisite' }, 403)
    end

    status = TaskStatus.status_for_name(params[:task_status_required])
    prereq.update!(task_status_id: status.id)

    true
  end

  desc 'Remove task definition prerequisite'
  params do
    requires :unit_id, type: Integer, desc: 'The unit that has the task definition'
    requires :task_def_id, type: Integer, desc: 'The task definition to remove the prerequisite from'
    requires :prerequisite_id, type: Integer, desc: 'The prerequisite task definition to remove'
  end
  delete '/units/:unit_id/task_definitions/:task_def_id/prerequisites/:prerequisite_id' do
    unit = Unit.find(params[:unit_id])
    task_def = unit.task_definitions.find(params[:task_def_id])
    error!({ error: 'Module task prerequisites are managed on the module definition' }, 403) if task_def.module_task_definition
    prereq_task = unit.task_definitions.find(params[:prerequisite_id])

    unless authorise? current_user, task_def, :create_task_prerequisite
      error!({ error: 'Not authorised to remove task prerequisite' }, 403)
    end

    prereq_record = TaskPrerequisite.find_by(task_definition: task_def, prerequisite: prereq_task)
    if prereq_record.nil?
      error!({ error: 'Prerequisite not found' }, 404)
    end

    prereq_record.destroy

    true
  end

  desc 'Compress all submission files for a task definition into zip file'
  params do
    requires :unit_id, type: Integer, desc: 'The unit that has the task definition'
    requires :task_def_id, type: Integer, desc: 'The task definition to download submissions for'
  end
  get '/submission/units/:unit_id/task_definitions/:task_def_id/download_submissions/zip' do
    unit = Unit.find(params[:unit_id])
    unless authorise? current_user, unit, :get_students
      error!({ error: "Not authorised to download submission files" }, 403)
    end

    td = unit.task_definitions.find(params[:task_def_id])

    # Queue submission files download to sidekiq
    job_id = DownloadSubmissionFilesJob.perform_async(current_user.id, unit.id, td.id)
    job = setup_job(job_id)

    present job, with: Entities::SidekiqJobEntity
  end

  desc 'Compress all submission pdfs for a task definition into zip file'
  params do
    requires :unit_id, type: Integer, desc: 'The unit that has the task definition'
    requires :task_def_id, type: Integer, desc: 'The task definition to download submissions for'
  end
  get '/submission/units/:unit_id/task_definitions/:task_def_id/student_pdfs/zip' do
    unit = Unit.find(params[:unit_id])
    unless authorise? current_user, unit, :get_students
      error!({ error: "Not authorised to download submission pdfs" }, 403)
    end

    td = unit.task_definitions.find(params[:task_def_id])

    # Queue submission pdfs download to sidekiq
    job_id = DownloadSubmissionPdfsJob.perform_async(current_user.id, unit.id, td.id)
    job = setup_job(job_id)

    present job, with: Entities::SidekiqJobEntity
  end

  # desc 'Retrieve the contents of the overseer execution script'
  # params do
  #   requires :unit_id, type: Integer, desc: 'The unit that has the task definition'
  #   requires :task_def_id, type: Integer, desc: 'The task definition to download submissions for'
  # end
  # get '/units/:unit_id/task_definitions/:task_def_id/overseer_script' do
  #   unit = Unit.find(params[:unit_id])
  #   unless authorise? current_user, unit, :add_task_def
  #     error!({ error: 'Not authorised to edit task details of unit' }, 403)
  #   end

  #   td = unit.task_definitions.find(params[:task_def_id])

  #   script_path = td.task_assessment_script

  #   content = File.read(script_path)
  #   content
  # end

  # desc 'Update the contents of the overseer execution script'
  # params do
  #   requires :unit_id, type: Integer, desc: 'The unit that has the task definition'
  #   requires :task_def_id, type: Integer, desc: 'The task definition to download submissions for'
  #   requires :script_content, type: String, desc: 'Content of the overseer execution script'
  # end
  # put '/units/:unit_id/task_definitions/:task_def_id/overseer_script' do
  #   unit = Unit.find(params[:unit_id])
  #   unless authorise? current_user, unit, :add_task_def
  #     error!({ error: 'Not authorised to edit task details of unit' }, 403)
  #   end

  #   td = unit.task_definitions.find(params[:task_def_id])

  #   script_path = td.task_assessment_script

  #   decoded = Base64.urlsafe_decode64(params[:script_content])

  #   File.write(script_path, decoded)
  #   status 200
  # end

end
