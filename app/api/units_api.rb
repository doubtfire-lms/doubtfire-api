require 'grape'
require 'csv_helper'
require 'entities/unit_entity'

class UnitsApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers
  helpers MimeCheckHelpers
  helpers CsvHelper
  helpers SidekiqHelper
  helpers FileHelper

  before do
    authenticated?

    if params[:unit]
      for key in [:start_date, :end_date, :last_teaching_date] do
        if params[:unit][key].present?
          date_val = DateTime.parse(params[:unit][key])
          params[:unit][key] = date_val
        end
      end
    end
  end

  desc 'Get units related to the current user for admin purposes'
  params do
    optional :include_in_active, type: Boolean, desc: 'Include units that are not active'
  end
  get '/units' do
    unless authorise? current_user, User, :get_all_units
      error!({ error: 'Unable to list units' }, 403)
    end

    # gets only the units the current user can "see"
    units = Unit.for_user_admin(current_user)

    units = units.where('active = true') unless params[:include_in_active]

    present units, with: Entities::UnitEntity, user: current_user, summary_only: true, in_unit: true
  end

  desc "Get a unit's details"
  get '/units/:id' do
    unit = Unit.includes(
      { unit_roles: [:role, :user] },
      { task_definitions: [:tutorial_stream, :overseer_steps, :discussion_prompts, :grade_due_dates, :task_prerequisites, { learning_outcomes: :linked_outcomes }] },
      { learning_outcomes: :linked_outcomes },
      { unit_content_links: :unit_content_site },
      { tutorial_streams: :activity_type },
      { tutorials: [{ unit_role: :user }, :tutorial_stream] },
      :group_sets,
      :groups
    ).find(params[:id])

    unless (authorise? current_user, unit, :get_unit) || (authorise? current_user, User, :admin_units)
      error!({ error: "Couldn't find Unit with id=#{params[:id]}" }, 403)
    end

    my_unit_role = unit.unit_roles.find { |unit_role| unit_role.user_id == current_user.id }
    my_role = unit.role_for(current_user)
    my_role = Role.convenor if current_user.observe_all_units? && my_unit_role.nil?
    # An administrator can also have a student project. Keep that role for the student dashboard.
    include_task_config = current_user.has_admin_capability? || Role.teaching_staff_ids.include?(my_role&.id)
    ordered_task_definition_ids = unit.ordered_task_definitions.pluck(:id)
    task_content_links = {}
    if unit.task_definitions.any? && unit.unit_content_links.any?
      links_by_id = unit.unit_content_links.index_by(&:id)
      # Match with MySQL's collation, as the original find_by fallback did.
      UnitContentLink
        .joins('INNER JOIN task_definitions ON task_definitions.unit_id = unit_content_links.unit_id AND task_definitions.abbreviation = unit_content_links.context_key')
        .where(task_definitions: { unit_id: unit.id }, context_type: %w[task_definition task_definition_resource])
        .pluck('task_definitions.id', 'unit_content_links.id', 'unit_content_links.context_type')
        .each do |task_definition_id, link_id, context_type|
          (task_content_links[task_definition_id] ||= {})[context_type] = links_by_id.fetch(link_id)
        end
    end
    tutorial_student_counts = TutorialEnrolment.joins(:project).where(tutorial_id: unit.tutorials.map(&:id), projects: { enrolled: true }).group(:tutorial_id).count
    group_student_counts = GroupMembership.joins(:project).where(group_id: unit.groups.map(&:id), active: true, projects: { enrolled: true }).group(:group_id).count
    group_student_counts.merge!(ProgramMembership.counts(unit)) if unit.program_id? || unit.program_definition_id?
    present unit, with: Entities::UnitEntity, user: current_user, my_role: my_role, in_unit: true,
                  include_task_config: include_task_config,
                  preloaded_unit: true, my_unit_role_id: my_unit_role&.id,
                  tutorial_student_counts: tutorial_student_counts, group_student_counts: group_student_counts,
                  ordered_task_definition_ids: ordered_task_definition_ids, task_content_links: task_content_links
  end

  desc 'Update unit'
  params do
    requires :id, type: Integer, desc: 'The unit id to update'
    requires :unit, type: Hash do
      optional :name, type: String
      optional :code, type: String
      optional :description, type: String
      optional :active, type: Boolean
      optional :teaching_period_id, type: Integer
      optional :start_date, type: Date
      optional :end_date, type: Date
      optional :last_teaching_date, type: Date
      optional :main_convenor_id, type: Integer
      optional :auto_apply_extension_before_deadline, type: Boolean, desc: 'Indicates if extensions before the deadline should be automatically applied'
      optional :mark_late_submissions_as_assess_in_portfolio, type: Boolean, desc: 'Indicates if late submissions should be set Time Exceeded or Assess in Portfolio'
      optional :send_notifications, type: Boolean, desc: 'Indicates if notification email digests are sent'
      optional :generate_weekly_summaries, type: Boolean, desc: 'Indicates if weekly summary notifications are created'
      optional :enable_sync_timetable, type: Boolean, desc: 'Sync to timetable automatically if supported by deployment'
      optional :enable_sync_enrolments, type: Boolean, desc: 'Sync student enrolments automatically if supported by deployment'
      optional :draft_task_definition_id, type: Integer, desc: 'Indicates the ID of the task definition used as the "draft learning summary task"'
      optional :portfolio_auto_generation_date, type: Date, desc: 'Indicates a date where student portfolio will automatically compile'
      optional :allow_flexible_dates, type: Boolean, desc: 'Can turn on/off flexible dates for tasks in this unit'
      optional :allow_student_extension_requests, type: Boolean, desc: 'Can turn on/off student extension requests'
      optional :allow_student_change_tutorial, type: Boolean, desc: 'Can turn on/off student ability to change tutorials'
      optional :extension_weeks_on_resubmit_request, type: Integer, desc: 'Determines the number of weeks extension on a resubmit request'
      optional :overseer_image_id, type: Integer, desc: 'The id of the docker image used with '
      optional :assessment_enabled, type: Boolean
      optional :feedback_warning_threshold_days, type: Integer, desc: 'Number of days since a submission without feedback before its highlighted in the tutors inbox'
      optional :feedback_overflow_threshold_days, type: Integer, desc: 'Number of days since a submission without feedback before its added to overflow marking'
      optional :discuss_timeout_enabled, type: Boolean, desc: 'Move stale Discuss tasks back to Fix and Resubmit after a warning period'
      optional :discuss_timeout_warning_days, type: Integer, desc: 'Number of days in Discuss before warning the student'
      optional :discuss_timeout_expire_days, type: Integer, desc: 'Number of days in Discuss before moving the task to Fix and Resubmit'
      optional :enforce_feedback_before_discussed_in_class, type: Boolean, desc: 'Require feedback to be completed before tasks can be marked discussed in class'
      optional :grade_definitions, type: Array do
        requires :id, type: String
        requires :value, type: Integer
        requires :label, type: String
        requires :abbreviation, type: String
      end

      mutually_exclusive :teaching_period_id, :start_date
      mutually_exclusive :teaching_period_id, :end_date
      mutually_exclusive :teaching_period_id, :last_teaching_date
    end
  end
  put '/units/:id' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :update
      error!({ error: 'Not authorised to update this unit' }, 403)
    end
    unit_parameters = ActionController::Parameters.new(params)
                                                  .require(:unit)
                                                  .permit(:name,
                                                          :code,
                                                          :description,
                                                          :start_date,
                                                          :end_date,
                                                          :last_teaching_date,
                                                          :teaching_period_id,
                                                          :active,
                                                          :main_convenor_id,
                                                          :auto_apply_extension_before_deadline,
                                                          :mark_late_submissions_as_assess_in_portfolio,
                                                          :send_notifications,
                                                          :generate_weekly_summaries,
                                                          :enable_sync_timetable,
                                                          :enable_sync_enrolments,
                                                          :draft_task_definition_id,
                                                          :portfolio_auto_generation_date,
                                                          :allow_flexible_dates,
                                                          :allow_student_extension_requests,
                                                          :extension_weeks_on_resubmit_request,
                                                          :allow_student_change_tutorial,
                                                          :overseer_image_id,
                                                          :assessment_enabled,
                                                          :feedback_warning_threshold_days,
                                                          :feedback_overflow_threshold_days,
                                                          :discuss_timeout_enabled,
                                                          :discuss_timeout_warning_days,
                                                          :discuss_timeout_expire_days,
                                                          :enforce_feedback_before_discussed_in_class,
                                                          grade_definitions: [:id, :value, :label, :abbreviation]
                                                          )

    if unit.learning_module?
      unit_parameters = unit_parameters.except(:teaching_period_id, :start_date, :end_date, :last_teaching_date)
    elsif unit.teaching_period_id.present? && (unit_parameters.key?(:start_date) || unit_parameters['teaching_period_id'] == -1)
      unit.teaching_period = nil
      unit_parameters.delete('teaching_period_id')
    end

    if unit_parameters[:draft_task_definition_id].present?
      # Ensure the task definition belongs to unit
      unless unit.task_definitions.exists?(unit_parameters[:draft_task_definition_id])
        error!({ error: 'Draft task definition ID does not belong to unit' }, 403)
      end

      # Validate that the task only has 1 upload requirement and it is a document
      task = TaskDefinition.find(unit_parameters[:draft_task_definition_id])
      if task.upload_requirements.length != 1 || task.upload_requirements.first['type'] != "document"
        error!({ error: 'Task definition should contain only a single document upload' }, 403)
      end
    end

    unit.update!(unit_parameters)
    unit_parameters[:code] = unit.code
    unit_parameters[:name] = unit.name
    unit_parameters[:description] = unit.description
    present unit_parameters, with: Grape::Presenters::Presenter
  end

  desc 'Create unit'
  params do
    requires :unit, type: Hash do
      requires :name, type: String
      requires :code, type: String
      optional :description, type: String
      optional :active, type: Boolean
      optional :learning_module, type: Boolean
      optional :teaching_period_id, type: Integer
      optional :start_date, type: Date
      optional :end_date, type: Date
      optional :last_teaching_date, type: Date
      optional :main_convenor_user_id, type: Integer
      optional :auto_apply_extension_before_deadline, type: Boolean, desc: 'Indicates if extensions before the deadline should be automatically applied', default: true
      optional :mark_late_submissions_as_assess_in_portfolio, type: Boolean, desc: 'Indicates if late submissions should be set to Time Exceeded or Assess in Portfolio', default: true
      optional :send_notifications, type: Boolean, desc: 'Indicates if notification email digests are sent', default: true
      optional :generate_weekly_summaries, type: Boolean, desc: 'Indicates if weekly summary notifications are created', default: true
      optional :enable_sync_timetable, type: Boolean, desc: 'Sync to timetable automatically if supported by deployment', default: true
      optional :enable_sync_enrolments, type: Boolean, desc: 'Sync student enrolments automatically if supported by deployment', default: true
      optional :allow_flexible_dates, type: Boolean, desc: 'Can turn on/off flexible dates for tasks in this unit', default: true
      optional :allow_student_extension_requests, type: Boolean, desc: 'Can turn on/off student extension requests', default: true
      optional :extension_weeks_on_resubmit_request, type: Integer, desc: 'Determines the number of weeks extension on a resubmit request', default: 1
      optional :portfolio_auto_generation_date, type: Date, desc: 'Indicates a date where student portfolio will automatically compile'
      optional :allow_student_change_tutorial, type: Boolean, desc: 'Can turn on/off student ability to change tutorials', default: true
      optional :feedback_warning_threshold_days, type: Integer, desc: 'Number of days since a submission without feedback before its highlighted in the tutors inbox'
      optional :feedback_overflow_threshold_days, type: Integer, desc: 'Number of days since a submission without feedback before its added to overflow marking'
      optional :discuss_timeout_enabled, type: Boolean, desc: 'Move stale Discuss tasks back to Fix and Resubmit after a warning period', default: false
      optional :discuss_timeout_warning_days, type: Integer, desc: 'Number of days in Discuss before warning the student', default: 7
      optional :discuss_timeout_expire_days, type: Integer, desc: 'Number of days in Discuss before moving the task to Fix and Resubmit', default: 14
      optional :enforce_feedback_before_discussed_in_class, type: Boolean, desc: 'Require feedback to be completed before tasks can be marked discussed in class', default: false
      optional :grade_definitions, type: Array do
        requires :id, type: String
        requires :value, type: Integer
        requires :label, type: String
        requires :abbreviation, type: String
      end

      mutually_exclusive :teaching_period_id, :start_date
      mutually_exclusive :teaching_period_id, :end_date
      mutually_exclusive :teaching_period_id, :last_teaching_date
      all_or_none_of :start_date, :end_date
    end
  end
  post '/units' do
    unless authorise? current_user, User, :create_unit
      error!({ error: 'Not authorised to create a unit' }, 403)
    end

    unit_parameters = ActionController::Parameters.new(params)
                                                  .require(:unit)
                                                  .permit(
                                                    :name,
                                                    :code,
                                                    :learning_module,
                                                    :teaching_period_id,
                                                    :description,
                                                    :start_date,
                                                    :end_date,
                                                    :last_teaching_date,
                                                    :auto_apply_extension_before_deadline,
                                                    :mark_late_submissions_as_assess_in_portfolio,
                                                    :send_notifications,
                                                    :generate_weekly_summaries,
                                                    :enable_sync_timetable,
                                                    :enable_sync_enrolments,
                                                    :allow_flexible_dates,
                                                    :allow_student_extension_requests,
                                                    :extension_weeks_on_resubmit_request,
                                                    :portfolio_auto_generation_date,
                                                    :allow_student_change_tutorial,
                                                    :feedback_warning_threshold_days,
                                                    :feedback_overflow_threshold_days,
                                                    :discuss_timeout_enabled,
                                                    :discuss_timeout_warning_days,
                                                    :discuss_timeout_expire_days,
                                                    :enforce_feedback_before_discussed_in_class,
                                                    grade_definitions: [:id, :value, :label, :abbreviation]
                                                  )

    # Ensure the user is authorised to convene units
    unless authorise? current_user, User, :convene_units
      error!({ error: 'You are not authorised to manage units' }, 403)
    end

    # Identify main convenor - ensure they have the correct role
    main_convenor_user = params[:unit][:main_convenor_user_id].present? ? User.find(params[:unit][:main_convenor_user_id]) : current_user

    if main_convenor_user.blank?
      error!({ error: 'Main convenor user not found' }, 403)
    end

    unless authorise? main_convenor_user, User, :convene_units
      error!({ error: 'Main convenor is not authorised to manage units' }, 403)
    end

    if unit_parameters[:description].nil?
      unit_parameters[:description] = unit_parameters[:name]
    end

    teaching_period_id = unit_parameters[:teaching_period_id]
    if unit_parameters[:learning_module]
      unit_parameters = unit_parameters.except(:teaching_period_id, :start_date, :end_date, :last_teaching_date)
      unit_parameters.merge!(active: false, send_notifications: false, generate_weekly_summaries: false,
                             enable_sync_timetable: false, enable_sync_enrolments: false, allow_flexible_dates: false)
    elsif teaching_period_id.blank?
      if unit_parameters[:start_date].nil?
        start_date = Date.parse('Monday')
        delta = start_date > Time.zone.today ? 0 : 7
        unit_parameters[:start_date] = start_date + delta
      end

      if unit_parameters[:end_date].nil?
        unit_parameters[:end_date] = unit_parameters[:start_date] + 16.weeks
      end
    else
      if unit_parameters[:start_date].present? || unit_parameters[:end_date].present?
        error!({ error: 'Cannot specify dates as teaching period is selected' }, 403)
      end
    end

    unit = Unit.create!(unit_parameters)

    # Employ the main convenor
    unit.employ_staff(main_convenor_user, Role.convenor)
    present unit, with: Entities::UnitEntity, my_role: Role.convenor, in_unit: true, include_task_config: true
  end

  desc 'Rollover unit'
  params do
    optional :teaching_period_id, type: Integer, desc: 'The teaching period to rollover to'
    optional :start_date, type: Date, desc: 'The start date of the new unit'
    optional :end_date, type: Date, desc: 'The end date of the new unit'
    optional :last_teaching_date, type: Date, desc: 'The final day of teaching for a unit without a teaching period'
    optional :new_unit_code, type: String, desc: 'The unit code for the new unit'

    exactly_one_of :teaching_period_id, :start_date
    all_or_none_of :start_date, :end_date
    mutually_exclusive :teaching_period_id, :last_teaching_date
  end
  post '/units/:id/rollover' do
    unit = Unit.find(params[:id])

    if !(authorise?(current_user, User, :rollover) || authorise?(current_user, unit, :rollover_unit))
      error!({ error: 'Not authorised to rollover a unit' }, 403)
    end

    error!({ error: 'Learning modules do not roll over' }, 422) if unit.learning_module?

    teaching_period_id = params[:teaching_period_id]
    if unit.program_id?
      next_program = ProgramRollover.destination!(unit, teaching_period_id, params[:start_date])
      unless authorise?(current_user, next_program, :employ_staff)
        error!({ error: 'A convenor of the new Program must roll over this child Unit.' }, 403)
      end
    end

    # A failed rollover should not leave a partially copied unit behind
    result = Unit.transaction do
      period = TeachingPeriod.find(teaching_period_id) if teaching_period_id
      new_unit = unit.rollover(period, params[:start_date], params[:end_date], params[:new_unit_code],
                               params[:last_teaching_date], next_program: next_program)
      new_unit.employ_staff(current_user, Role.convenor)
      new_unit
    end

    my_role = result.role_for(current_user)

    present result, with: Entities::UnitEntity, my_role: my_role, user: current_user, in_unit: true, include_task_config: true
  end

  desc 'Download the tasks that are awaiting feedback for a unit'
  get '/units/:id/feedback' do
    unit = Unit.find(params[:id])

    unless authorise? current_user, unit, :get_students
      error!({ error: 'Not authorised to provide feedback for this unit' }, 403)
    end

    tasks = unit.tasks_awaiting_feedback(current_user)
    present unit.tasks_as_hash(tasks), with: Grape::Presenters::Presenter
  end

  desc 'Download the tasks that should be listed under the task inbox'
  params do
    optional :my_students_only, type: Boolean, desc: 'Show tasks from all tutorials or just the ones you teach'
    optional :view_as_unit_role_id, type: Integer, desc: 'Show the inbox of another staff member in this unit'
  end
  get '/units/:id/tasks/inbox' do
    unit = Unit.find(params[:id])

    unless authorise? current_user, unit, :get_students
      error!({ error: 'Not authorised to provide feedback for this unit' }, 403)
    end

    inbox_user = current_user
    if params[:view_as_unit_role_id].present?
      unless authorise? current_user, unit, :view_staff_inbox
        error!({ error: 'Not authorised to view the inbox of other staff' }, 403)
      end

      inbox_user = unit.staff.find(params[:view_as_unit_role_id]).user
    end

    my_students_only = params[:my_students_only] || false

    tasks = unit.tasks_for_task_inbox(inbox_user, my_students_only)
    present unit.tasks_as_hash(tasks), with: Grape::Presenters::Presenter
  end

  desc 'Get tasks ready for moderation'
  params do
    optional :count_only, type: Boolean, default: false
  end
  get '/units/:id/tasks/moderation' do
    unit = Unit.find(params[:id])
    unless authorise?(current_user, unit, :get_students) && authorise?(current_user, unit, :provide_feedback)
      error!({ error: 'Not authorised to provide feedback for this unit' }, 403)
    end

    tasks = unit.tasks_for_moderation(current_user)
    if params[:count_only]
      { count: tasks.count(:id) }
    else
      # Escalations first, then oldest feedback first. The join already has the
      # moderation type, so there is no need to load each task's association.
      rows = tasks.order(Arel.sql("CASE WHEN moderated_tasks.moderation_type = 'escalation' THEN 0 ELSE 1 END"),
                         :last_tutor_feedback_at, :id)
                  .pluck('tasks.id', 'tasks.project_id', 'tasks.task_definition_id', 'tasks.task_status_id',
                         'tasks.completion_date', 'tasks.submission_date', 'moderated_tasks.moderation_type',
                         'tasks.last_tutor_feedback_at')
      data = rows.uniq(&:first).map do |id, project_id, definition_id, status_id, completed, submitted, type, _feedback|
        {
          id: id, project_id: project_id, task_definition_id: definition_id,
          status: TaskStatus.id_to_key(status_id), completion_date: completed,
          submission_date: submitted, moderation_type: type
        }
      end
      present data, with: Grape::Presenters::Presenter
    end
  end

  desc 'Get tasks ready for overflow marking'
  get '/units/:id/tasks/overflow' do
    unit = Unit.find(params[:id])

    unless authorise? current_user, unit, :get_students
      error!({ error: 'Not authorised to provide feedback for this unit' }, 403)
    end

    unless authorise? current_user, unit, :provide_feedback
      error!({ error: 'Not authorised to provide feedback for this unit' }, 403)
    end

    unit_role = unit.unit_role_for(current_user)
    unless unit_role&.can_mark_overflow_tasks?
      error!({ error: 'Not authorised to access overflow queue' }, 403)
    end

    tasks = unit.tasks_for_overflow_marking(current_user)
    present unit.tasks_as_hash(tasks), with: Grape::Presenters::Presenter
  end

  desc 'Download the grades for a unit'
  get '/units/:id/grades' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :download_grades
      error!({ error: 'Not authorised to download grades for this unit' }, 403)
    end

    content_type 'application/octet-stream'
    header['Content-Disposition'] = "attachment; filename=#{unit.code}-Grades.csv"
    header['Access-Control-Expose-Headers'] = 'Content-Disposition'
    env['api.format'] = :binary

    unit.student_grades_csv
  end

  desc 'Upload CSV of all the students in a unit'
  params do
    requires :file, type: File, desc: 'CSV upload file.'
  end
  post '/csv/units/:id' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :upload_csv
      error!({ error: "Not authorised to upload CSV of students to #{unit.code}" }, 403)
    end

    if params[:file].blank?
      error!({ error: "No file uploaded" }, 403)
    end

    ensure_csv!(params[:file][:tempfile])

    import_csv_dir = Rails.root.join(FileHelper.tmp_file_dir, 'csv')

    file_name = File.join(import_csv_dir, "import-student-csv-#{unit.id}-#{Process.pid}-#{Thread.current.object_id}.csv")
    FileUtils.mkdir_p(import_csv_dir)

    csv = CSV.read(params[:file][:tempfile], headers: true)
    CSV.open(file_name, "w", write_headers: true, headers: csv.headers) do |out|
      csv.each { |row| out << row }
    end

    # Queue student import onto sidekiq
    job_id = ImportStudentsCsvJob.perform_async(unit.id, file_name)
    job = setup_job(job_id)
    present job, with: Entities::SidekiqJobEntity
  end

  desc 'Upload CSV of staff notes for students in a unit'
  params do
    requires :file, type: File, desc: 'CSV upload file.'
  end
  post '/csv/units/:id/staff_notes' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :upload_staff_notes_csv
      error!({ error: "Not authorised to upload staff notes to #{unit.code}" }, 403)
    end

    if params[:file].blank?
      error!({ error: "No file uploaded" }, 403)
    end

    ensure_csv!(params[:file][:tempfile])

    import_csv_dir = Rails.root.join(FileHelper.tmp_file_dir, 'csv')
    file_name = File.join(import_csv_dir, "import-staff-notes-csv-#{unit.id}-#{Process.pid}-#{Thread.current.object_id}-#{current_user.id}.csv")
    FileUtils.mkdir_p(import_csv_dir)

    csv = CSV.read(params[:file][:tempfile], headers: true)
    CSV.open(file_name, "w", write_headers: true, headers: csv.headers) do |out|
      csv.each { |row| out << row }
    end

    job_id = ImportStaffNotesCsvJob.perform_async(unit.id, current_user.id, file_name)
    job = setup_job(job_id)
    present job, with: Entities::SidekiqJobEntity
  end

  desc 'Upload CSV with the students to un-enrol from the unit'
  params do
    requires :file, type: File, desc: 'CSV upload file.'
  end
  post '/csv/units/:id/withdraw' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :upload_csv
      error!({ error: "Not authorised to upload CSV of students to #{unit.code}" }, 403)
    end

    if params[:file].blank?
      error!({ error: "No file uploaded" }, 403)
    end

    path = params[:file][:tempfile].path

    ensure_csv! path

    # Actually withdraw...
    response = unit.unenrol_users_from_csv(File.new(path))
    usernames = response[:success].map { |result| result[:row]['username'] }
    user_ids = User.where(username: usernames).pluck(:id)
    logger.info "Bulk withdraw: user=#{current_user.username} unit_id=#{unit.id} count=#{user_ids.count} ids=#{user_ids.inspect}"
    present response, with: Grape::Presenters::Presenter
  end

  desc 'Download CSV of all students in this unit'
  get '/csv/units/:id' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :download_unit_csv
      error!({ error: "Not authorised to download CSV of students enrolled in #{unit.code}" }, 403)
    end

    content_type 'application/octet-stream'
    header['Content-Disposition'] = "attachment; filename=#{unit.code}-Students.csv"
    header['Access-Control-Expose-Headers'] = 'Content-Disposition'
    env['api.format'] = :binary
    logger.info "Unit CSV download: user=#{current_user.username} unit_id=#{unit.id}"
    unit.export_users_to_csv
  end

  desc 'Download CSV of tutor times summary'
  params do
    optional :start_date, type: Date, desc: 'Filter sessions starting from this date'
    optional :end_date, type: Date, desc: 'Filter sessions up to this date'
    optional :timezone, type: String, desc: 'Requested timezone to search sessions for'
    optional :ignore_sessions_during_tutorials, type: Boolean, desc: 'Filter out sessions that occured during tutorials'
  end
  get '/csv/units/:id/tutor_times_summary' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :get_tutor_times_summary
      error!({ error: "Not authorised to download CSV of marking session summary in #{unit.code}" }, 403)
    end

    ignore_sessions_during_tutorials = params[:ignore_sessions_during_tutorials] || false

    job_id = DownloadUnitTutorTimesSummaryJob.perform_async(
      unit.id,
      params[:start_date]&.to_s,
      params[:end_date]&.to_s,
      params[:timezone]&.to_s,
      ignore_sessions_during_tutorials
    )

    job = setup_job(job_id)
    present job, with: Entities::SidekiqJobEntity
  end

  desc 'Download CSV of marking sessions for current unit role'
  params do
    optional :start_date, type: Date, desc: 'Filter sessions starting from this date'
    optional :end_date, type: Date, desc: 'Filter sessions up to this date'
    optional :timezone, type: String, desc: 'Requested timezone to search sessions for'
  end
  get '/csv/units/:id/my_marking_sessions' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :get_marking_sessions
      error!({ error: "Not authorised to download CSV of marking sessions for #{unit.code}" }, 403)
    end

    unit_role = unit.unit_role_for(current_user)
    unless unit_role || current_user.has_admin_capability?
      error!({ error: "Not authorised to download CSV of marking sessions for #{unit.code}" }, 403)
    end

    job_id = DownloadMarkingSessionsJob.perform_async(
      unit_role&.id,
      params[:start_date]&.to_s,
      params[:end_date]&.to_s,
      params[:timezone]&.to_s,
      current_user.id,
      unit.id,
    )

    job = setup_job(job_id)
    present job, with: Entities::SidekiqJobEntity
  end

  desc 'Download CSV of how many times each task changed status'
  get '/csv/units/:id/task_assessment_counts' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :download_unit_csv
      error!({ error: "Not authorised to download CSV of student tasks in #{unit.code}" }, 403)
    end

    job_id = DownloadTaskAssessmentCountsCsvJob.perform_async(unit.id)
    job = setup_job(job_id)
    present job, with: Entities::SidekiqJobEntity
  end

  desc 'Download CSV of all student tasks awaiting feedback in this unit'
  get '/csv/units/:id/tasks_awaiting_feedback' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :download_unit_csv
      error!({ error: "Not authorised to download CSV of student tasks in #{unit.code}" }, 403)
    end

    job_id = DownloadTasksAwaitingFeedbackCsvJob.perform_async(unit.id)
    job = setup_job(job_id)
    present job, with: Entities::SidekiqJobEntity
  end

  desc 'Download CSV of overflow task claims in this unit'
  get '/csv/units/:id/overflow_task_claims' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :download_overflow_stats
      error!({ error: "Not authorised to download overflow task claim stats for #{unit.code}" }, 403)
    end

    job_id = DownloadOverflowTaskClaimsCsvJob.perform_async(unit.id)
    job = setup_job(job_id)
    present job, with: Entities::SidekiqJobEntity
  end

  desc 'Download CSV of all student tasks in this unit'
  get '/csv/units/:id/task_completion' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :download_unit_csv
      error!({ error: "Not authorised to download CSV of student tasks in #{unit.code}" }, 403)
    end

    job_id = DownloadTaskCompletionCsvJob.perform_async(unit.id)
    job = setup_job(job_id)
    present job, with: Entities::SidekiqJobEntity
  end

  desc 'Get the number of overflow tasks available to claim'
  get '/units/:id/stats/overflow_queue' do
    unit = Unit.find(params[:id])
    unless authorise?(current_user, unit, :view_convenor_dashboard) || unit.unit_role_for(current_user)&.can_mark_overflow_tasks?
      error!({ error: 'Not authorised to view overflow queue statistics' }, 403)
    end

    { available_to_claim_count: unit.overflow_available_to_claim_count }
  end

  desc 'Download the stats related to the number of students aiming for each grade'
  get '/units/:id/stats/student_target_grade' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :download_stats
      error!({ error: "Not authorised to download stats of student tasks in #{unit.code}" }, 403)
    end

    present unit.student_target_grade_stats, with: Grape::Presenters::Presenter
  end

  desc 'Download stats related to the status of students with tasks'
  get '/units/:id/stats/task_status_pct' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :download_stats
      error!({ error: "Not authorised to download stats of student tasks in #{unit.code}" }, 403)
    end

    present unit.task_status_stats, with: Grape::Presenters::Presenter
  end

  desc 'Download stats related to the number of completed tasks'
  get '/units/:id/stats/task_completion_stats' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :download_stats
      error!({ error: "Not authorised to download stats of student tasks in #{unit.code}" }, 403)
    end

    present unit.student_task_completion_stats, with: Grape::Presenters::Presenter
  end

  desc 'Get historical task completion snapshots'
  get '/units/:id/stats/task_completion_snapshots' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :download_stats
      error!({ error: "Not authorised to download stats of student tasks in #{unit.code}" }, 403)
    end

    path = unit.task_completion_snapshot_stats_path
    if path.nil?
      job_id = RefreshTaskCompletionSnapshotStatsJob.perform_async(unit.id)
      if job_id.nil?
        error!({ error: 'Analytics are rebuilding for this unit. Please try again later.' }, 409)
      end

      status 202
      present setup_job(job_id), with: Entities::SidekiqJobEntity
    else
      # The file is already gzipped JSON, newest first; the browser inflates it.
      content_type 'application/json'
      header 'Content-Encoding', 'gzip'
      env['api.format'] = :binary
      sendfile path
    end
  end

  desc 'Capture task completion snapshot immediately for this unit'
  post '/units/:id/stats/task_completion_snapshots/capture' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :capture_task_completion_snapshot
      error!({ error: "Not authorised to capture stats of student tasks in #{unit.code}" }, 403)
    end

    # Check if a snapshot was captured within the past 30 minutes
    recent_snapshot = unit.task_completion_snapshots.where('CAST(snapshot_timestamp AS UNSIGNED) > ?', 30.minutes.ago.to_i).order(snapshot_timestamp: :desc).first
    if recent_snapshot.present?
      recent_snapshot_time = recent_snapshot.snapshot_time
      remaining_seconds = [(recent_snapshot_time + 30.minutes - Time.zone.now).ceil, 0].max
      remaining_minutes = [(remaining_seconds / 60.0).ceil, 1].max
      error!({ error: "A snapshot was captured at #{recent_snapshot_time.strftime('%H:%M')}. Please wait #{remaining_minutes} more minute(s) before capturing another snapshot." }, 429)
    end

    job_id = AggregateTaskCompletionStatsJob.perform_async(unit.id)
    job = setup_job(job_id)
    present job, with: Entities::SidekiqJobEntity
  end

  desc 'Download stats related to the number of tasks assessed by each tutor'
  get '/csv/units/:id/tutor_assessments' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :download_stats
      error!({ error: "Not authorised to download stats of statistics for #{unit.code}" }, 403)
    end

    job_id = DownloadTutorAssessmentStatsJob.perform_async(unit.id)
    job = setup_job(job_id)
    present job, with: Entities::SidekiqJobEntity
  end

  desc 'Compress portfolios into zip file'
  get '/submission/units/:id/portfolio/zip' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :get_students
      error!({ error: "Not authorised to download portfolios for unit '#{unit.code}'" }, 403)
    end

    # Queue portfolio downloads to sidekiq
    job_id = DownloadPortfoliosJob.perform_async(current_user.id, unit.id)
    job = setup_job(job_id)

    present job, with: Entities::SidekiqJobEntity
  end

  desc 'Upload CSV of all the projects grades in the unit'
  params do
    requires :file, type: File, desc: 'CSV upload file.'
  end
  post '/units/:id/grades/csv' do
    unit = Unit.find(params[:id])

    unless authorise? current_user, unit, :upload_grades_csv
      error!({ error: "Not authorised to upload CSV of grades to #{unit.code}" }, 403)
    end

    if params[:file].blank?
      error!({ error: "No file uploaded" }, 403)
    end

    ensure_csv!(params[:file][:tempfile])

    import_csv_dir = Rails.root.join(FileHelper.tmp_file_dir, 'csv')

    file_name = File.join(import_csv_dir, "import-grades-csv-#{unit.id}-#{Process.pid}-#{Thread.current.object_id}-#{current_user.id}.csv")
    FileUtils.mkdir_p(import_csv_dir)

    csv = CSV.read(params[:file][:tempfile], headers: true)
    CSV.open(file_name, "w", write_headers: true, headers: csv.headers) do |out|
      csv.each { |row| out << row }
    end

    job_id = ImportGradesCsvJob.perform_async(unit.id, current_user.id, file_name)
    job = setup_job(job_id)
    present job, with: Entities::SidekiqJobEntity
  end

  desc 'Download CSV of staff notes'
  get '/csv/units/:id/staff_notes' do
    unit = Unit.find(params[:id])
    unless authorise? current_user, unit, :get_staff_notes
      error!({ error: "Not authorised to download CSV of marking session summary in #{unit.code}" }, 403)
    end

    content_type 'application/octet-stream'
    header['Content-Disposition'] = "attachment; filename=#{unit.code}-#{unit.id}-StaffNotes.csv"
    header['Access-Control-Expose-Headers'] = 'Content-Disposition'
    env['api.format'] = :binary

    unit.staff_notes_csv
  end
end
