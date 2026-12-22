class Float
  def signif(signs)
    Float("%.#{signs}f" % self)
  end
end

class Integer
  def signif(signs)
    Float(self)
  end
end

class Project < ApplicationRecord
  include ApplicationHelper
  include DbHelpers

  include PdfGeneration::ProjectCompilePortfolioModule

  belongs_to :unit, optional: false
  belongs_to :user, optional: false
  belongs_to :campus, optional: true
  belongs_to :assessor, class_name: 'User', optional: true

  # has_one :user, through: :student
  has_many :tasks, dependent: :destroy # Destroying a project will also nuke all of its tasks
  has_many :group_memberships, dependent: :destroy
  has_many :tutorial_enrolments, dependent: :destroy

  has_many :groups, -> { where('group_memberships.active = :value', value: true) }, through: :group_memberships
  has_many :task_engagements, through: :tasks
  has_many :comments, through: :tasks
  has_many :tutorial_enrolments, dependent: :destroy
  has_many :session_activities,  dependent: :destroy
  has_many :notifications, dependent: :destroy

  has_many :staff_notes, dependent: :destroy
  has_many :engagements, dependent: :destroy, inverse_of: :project
  has_many :engagement_projects, dependent: :destroy
  has_many :shared_engagements, through: :engagement_projects, source: :engagement

  # Callbacks - methods called are private
  before_destroy :can_destroy?

  validates :grade_rationale, length: { maximum: 4095, allow_blank: true }
  validates :spec_con_days, presence: true, numericality: { only_integer: true, greater_than_or_equal_to: 0 }, if: :spec_con_days_changed?

  validate :tutorial_enrolment_same_campus, if: :will_save_change_to_enrolled?

  after_update :check_withdraw_from_groups, if: :saved_change_to_enrolled?
  after_update :clear_notifications_on_withdrawal, if: :saved_change_to_enrolled?
  after_update :update_task_stats, if: :saved_change_to_target_grade? # TODO: consider making this an async task!
  after_update :revert_overdue_tasks, if: :saved_change_to_spec_con_days?
  after_save :restore_program_memberships, if: -> { enrolled? && (previously_new_record? || saved_change_to_enrolled?) }
  after_create_commit :initialize_module_tasks, if: :enrolled?
  after_update_commit -> { initialize_module_tasks }, if: -> { saved_change_to_enrolled? && enrolled? }

  def restore_program_memberships
    ProgramMembership.restore!(self) if unit.program_id?
  end

  scope :active_for_modules, -> { where(enrolled: true, unit_id: Unit.active_for_modules.select(:id)) }

  def module_progress_active?
    Project.active_for_modules.exists?(id)
  end

  def initialize_module_tasks
    placements = unit.task_definitions.where.not(module_task_definition_id: nil)
    return unless placements.exists? && module_progress_active?

    module_tasks = Task.joins(:project)
                       .where(task_definition_id: placements.select(:module_task_definition_id), projects: { user_id: user_id })
                       .index_by(&:task_definition_id)
    placements.where(module_task_definition_id: module_tasks.keys).find_each do |placement|
      link_module_task!(placement, module_tasks.fetch(placement.module_task_definition_id), queue_stats: false)
    end
    update_task_stats if module_tasks.any?
  end
  private :initialize_module_tasks

  # Don't create project if one already exists for user_id in this unit_id
  validates :user_id, uniqueness: { scope: :unit_id }
  validate :unit_accepts_enrolments

  def self.for_module_student!(unit, student)
    unit.projects.find_or_create_by!(user: student, enrolled: false) { |project| project.task_stats = DEFAULT_TASK_STATS }
  rescue ActiveRecord::RecordInvalid => e
    raise unless e.record.errors.of_kind?(:user_id, :taken)

    unit.projects.lock.find_by!(user: student, enrolled: false)
  end

  def unit_accepts_enrolments
    errors.add(:unit, 'does not accept student enrolments') if unit&.learning_module? && enrolled?
  end

  #
  # Permissions around project data
  #
  def self.permissions
    # What can students do with projects?
    student_role_permissions = [
      :get,
      :make_submission,
      :get_submission,
      :change,
      :reprocess_submission,
      :get_engagements,
      :comment_engagement
    ]
    # What can tutors do with projects?
    tutor_role_permissions = [
      :get,
      :trigger_week_end,
      :change_tutorial,
      :make_submission,
      :get_submission,
      :change,
      :assess,
      :change_campus,
      :get_staff_note,
      :create_staff_note,
      :reprocess_submission,
      :get_discussion_prompt,
      :get_engagements,
      :create_engagement,
      :edit_engagement,
      :delete_engagement,
      :comment_engagement
    ]

    # What can admins do with projects?
    admin_role_permissions = [
      :get,
      :change_tutorial,
      :make_submission,
      :get_submission,
      :change,
      :assess,
      :change_campus,
      :get_staff_note,
      :create_staff_note,
      :reprocess_submission,
      :get_discussion_prompt,
      :get_engagements,
      :create_engagement,
      :edit_engagement,
      :delete_engagement,
      :comment_engagement
    ]

    # What can auditors do with projects?
    auditor_role_permissions = [
      :get,
      :get_submission,
      :get_staff_note,
      :reprocess_submission,
      :get_discussion_prompt,
      :get_engagements
    ]

    # What can nil users do with projects?
    nil_role_permissions = []

    # Return permissions hash
    {
      student: student_role_permissions,
      tutor: tutor_role_permissions,
      admin: admin_role_permissions,
      auditor: auditor_role_permissions,
      nil: nil_role_permissions
    }
  end

  def role_for(user)
    user_role(user)
  end

  # Get all of the projects for the indicated user - with or without inactive units
  def self.for_user(user, include_inactive)
    # Limit to enrolled units... for this user
    result = where(enrolled: true).where('projects.user_id = :user_id', user_id: user.id)

    # Return the result if we include inactive units...
    return result if include_inactive

    # Otherwise link in units and only get active units
    result.joins(:unit).where('units.active = TRUE')
  end

  # Used to adjust the change tutorial permission in units that do not
  # allow students to change tutorials
  def specific_permission_hash(role, perm_hash, _other)
    result = perm_hash[role] unless perm_hash.nil?
    if result && role == :student && unit.allow_student_change_tutorial
      result << :change_tutorial
    end
    result
  end

  def enrol_in(tutorial)
    tutorial_enrolment = matching_enrolment(tutorial)
    return tutorial_enrolment if tutorial_enrolment.present? && tutorial_enrolment.tutorial_id == tutorial.id

    # Check if multiple enrolments changing to a single enrolment - due to no stream.
    # No need to delete if only 1, as that would be updated as well.
    if tutorial_enrolments.count > 1 && tutorial.tutorial_stream.nil?
      begin
        # So remove current enrolments
        tutorial_enrolments.destroy_all()
        # and there is no longer an associated tutorial enrolment
        tutorial_enrolment = nil
      rescue ActiveRecord::RecordNotDestroyed => e
        raise ActiveRecord::RecordNotDestroyed.new("Unable to change tutorial due to group enrolment in current tutorials.", e.record)
      end
    end

    if tutorial_enrolment.nil?
      tutorial_enrolment = TutorialEnrolment.new
      tutorial_enrolment.tutorial = tutorial
      tutorial_enrolment.project = self

      # Add this enrolment to aid and check project validation
      tutorial_enrolments << tutorial_enrolment

      tutorial_enrolment.save!

      # add after save to ensure valid tutorial_enrolments
      self.tutorial_enrolments << tutorial_enrolment
    else # there is an existing enrolment...
      tutorial_enrolment.tutorial = tutorial
      tutorial_enrolment.update!(tutorial_id: tutorial.id)
    end
    tutorial_enrolment
  end

  def enrolled_in?(tutorial)
    tutorial_enrolments.select { |e| e.tutorial_id == tutorial.id }.count > 0 || tutorial_enrolments.where(tutorial_id: tutorial.id).count > 0
  end

  # Find enrolment in same tutorial stream
  def matching_enrolment(tutorial)
    tutorial_enrolments
      .joins(:tutorial)
      .where('tutorials.tutorial_stream_id = :sid OR tutorials.tutorial_stream_id IS NULL OR :sid IS NULL', sid: tutorial.tutorial_stream_id)
      .first
  end

  # Check tutorial membership if there is a campus change
  def tutorial_enrolment_same_campus
    return unless enrolled && campus_id.present? && will_save_change_to_campus_id?

    if tutorial_enrolments.joins(:tutorial).where('tutorials.campus_id <> :cid', cid: campus_id).count > 0
      errors.add(:campus, "does not match with tutorial enrolments.")
    end
  end

  def log_details
    "#{id} - #{student.name} (#{student.username}) #{unit.code}"
  end

  #
  # All "discuss" and "demonstrate" become complete
  #
  def trigger_week_end(by_user)
    discuss_and_demonstrate_tasks.each { |task| task.trigger_transition(trigger: 'complete', by_user: by_user, quality: task.quality_pts) }
  end

  def student
    user
  end

  def tutors_and_tutorial
    current_tutor = nil
    first_tutor = true

    tutorial_enrolments
      .joins(tutorial: { unit_role: :user })
      .order('tutor')
      .select("tutorials.abbreviation as tutorial_abbr, #{db_concat('users.first_name', "' '", 'users.last_name')} as tutor")
      .map do |t|
        result = "#{t.tutor == current_tutor ? '' : "#{first_tutor ? '' : ') '}#{t.tutor} ("}#{t.tutorial_abbr}"
        current_tutor = t.tutor
        first_tutor = false
        result
      end.join(' ') + (first_tutor ? '' : ')')
  end

  def tutorial_enrolment_for_stream(tutorial_stream)
    tutorial_enrolments
      .joins(:tutorial)
      .where('tutorials.tutorial_stream_id = :sid OR tutorials.tutorial_stream_id IS NULL', sid: (tutorial_stream.presence&.id))
      .first
  end

  def tutorial_for_stream(tutorial_stream)
    enrolment = tutorial_enrolment_for_stream(tutorial_stream)
    enrolment.tutorial unless enrolment.nil?
  end

  def tutorial_for(task_definition)
    tutorial_for_stream(task_definition.tutorial_stream) unless task_definition.nil?
  end

  def tutor_for(task_definition)
    return if unit.learning_module?

    tutorial_for(task_definition)&.tutor || unit.main_convenor&.user
  end

  delegate :main_convenor_user, to: :unit

  def user_role(user)
    if unit.learning_module?
      return :student if module_student?(user)

      return nil
    end

    if user.present? && unit.tutors.where(id: user.id).count != 0 then :tutor
    elsif enrolled && user == student then :student
    elsif user.present? && user.role.id == Role.admin_id then :admin
    elsif user.present? && user.role.id == Role.auditor_id then :auditor
    else nil
    end
  end

  def module_student?(user)
    user&.id == user_id && StudentLearningModules.new(user).visible?(unit_id)
  end

  def active?
    unit.active
  end

  #
  # Get a string representation of the Target Grade
  #
  def target_grade_desc
    unit.grade_label(target_grade)
  end

  def reference_date
    [application_reference_date, unit.end_date].min
  end

  def task_details_for_shallow_serializer(user, task_definition_id: nil)
    teaching_breaks = unit.teaching_period&.breaks_for(campus) || []
    attention_audience = TaskComment.attention_audiences.fetch(user == student ? 'student' : 'staff')
    similarity_stats = TaskSimilarity
                       .select('task_id', 'COUNT(*) AS similarity_count', 'SUM(flagged) AS flagged_count')
                       .group(:task_id)
                       .to_sql
    scope = task_definition_id ? tasks.where(task_definition_id: task_definition_id) : tasks

    scope
      .joins(:task_status)
      .joins('LEFT JOIN tasks group_comment_tasks ON tasks.group_submission_id IS NOT NULL ' \
             'AND group_comment_tasks.group_submission_id = tasks.group_submission_id')
      .joins("LEFT JOIN comment_read_cursors crc ON crc.task_id = COALESCE(tasks.module_task_id, group_comment_tasks.id, tasks.id) AND crc.user_id = #{user.id.to_i}")
      .joins("LEFT JOIN task_comments ON " \
             "task_comments.task_id = COALESCE(tasks.module_task_id, group_comment_tasks.id, tasks.id) " \
             "AND (task_comments.attention_audience IS NULL OR task_comments.attention_audience = #{attention_audience}) " \
             "AND (task_comments.type IS NULL OR task_comments.type <> 'TaskStatusComment')")
      .joins("LEFT JOIN (#{similarity_stats}) task_similarity_stats ON task_similarity_stats.task_id = tasks.id")
      .select(
        "SUM(case when task_comments.user_id <> #{user.id.to_i} AND (crc.last_read_comment_id IS NULL OR task_comments.id > crc.last_read_comment_id) AND NOT task_comments.id is null then COALESCE(task_similarity_stats.similarity_count, 1) else 0 end) as number_unread", 'project_id', 'tasks.id as id',
        'task_definition_id', 'task_statuses.id as status_id',
        'completion_date', 'times_assessed', 'submission_date', 'tasks.grade as grade', 'quality_pts', 'include_in_portfolio', 'grade',
        'COALESCE(MAX(task_similarity_stats.flagged_count), 0) AS similar_to_count'
      )
      .group(
        'task_statuses.id', 'tasks.project_id', 'tasks.id', 'task_definition_id', 'status_id',
        'completion_date', 'times_assessed', 'submission_date', 'grade', 'quality_pts',
        'include_in_portfolio', 'grade'
      )
      .map do |r|
        t = Task.find(r.id)
        discuss_timeout_expiry_at = t.discuss_timeout_expiry_at(teaching_breaks: teaching_breaks)
        {
          id: r.id,
          status: TaskStatus.id_to_key(r.status_id),
          task_definition_id: r.task_definition_id,
          module_task_id: t.module_task_id,
          include_in_portfolio: r.include_in_portfolio,
          times_assessed: r.times_assessed,
          grade: r.grade,
          quality_pts: r.quality_pts,
          num_new_comments: r.number_unread,
          similarity_flag: AuthorisationHelpers.authorise?(user, t, :view_plagiarism) ? r.similar_to_count > 0 : false,
          extensions: t.extensions,
          scorm_extensions: t.effective_scorm_extensions,
          due_date: t.due_date,
          moved_to_discuss_at: t.moved_to_discuss_at,
          discuss_timeout_expiry_at: discuss_timeout_expiry_at,
          discuss_timeout_expiry_date: discuss_timeout_expiry_at&.to_date,
          submission_date: t.submission_date,
          completion_date: t.completion_date,
          target_start_date: t.target_start_date,
          target_due_date: t.target_due_date
        }
      end
  end

  def assigned_tasks
    tasks.joins(:task_definition).where('task_definitions.target_grade <= :target', target: target_grade)
  end

  def target_grade=(value)
    self[:target_grade] = value
  end

  #
  # Get task_definitions and status for the current student for all tasks that are <= the target
  #
  def task_definitions_and_status(target)
    assigned_task_defs_for_grade(target)
      .includes(:task_prerequisites)
      .order("start_date ASC, abbreviation ASC")
      .map { |td|
      if has_task_for_task_definition? td
        task = task_for_task_definition(td)
        { task_definition: td, task: task, status: task.status }
      else
        { task_definition: td, task: nil, status: :not_started }
      end
    }
      .select { |r| [:not_started, :redo, :need_help, :working_on_it, :fix_and_resubmit, :demonstrate, :discuss].include? r[:status] }
  end

  #
  # Calculate a list of the top 5 task definitions the student should focus on,
  # in order of priority with reason.
  #
  def top_tasks
    result = []

    to_target = lambda { |ts| ts[:task].nil? ? ts[:task_definition].target_date : ts[:task].due_date }

    #
    # Get list of tasks that could be top tasks...
    #
    task_states = task_definitions_and_status(target_grade)
    task_states.select! do |task_state|
      task_state[:task_definition].task_prerequisites.all? { |prerequisite| prerequisite.met_for?(self) }
    end

    #
    # Start with overdue...
    #
    overdue_tasks = task_states.select { |ts| to_target.call(ts) < Time.zone.today }

    for i in unit.grade_values
      graded_tasks = overdue_tasks.select { |ts| ts[:task_definition].target_grade == i  }

      graded_tasks.each do |ts|
        result << { task_definition: ts[:task_definition], status: ts[:status], reason: :overdue }
      end

      # pick the top 5
      return result.slice(0..4) if result.count >= 5
    end

    #
    # Add in soon tasks...
    #
    soon_tasks = task_states.select { |ts| to_target.call(ts) >= Time.zone.today && to_target.call(ts) < Time.zone.today + 7.days }

    for i in unit.grade_values
      graded_tasks = soon_tasks.select { |ts| ts[:task_definition].target_grade == i }

      graded_tasks.each do |ts|
        result << { task_definition: ts[:task_definition], status: ts[:status], reason: :soon }
      end

      return result.slice(0..4) if result.count >= 5
    end

    #
    # Add in ahead tasks...
    #
    ahead_tasks = task_states.select { |ts| to_target.call(ts) >= Time.zone.today + 7.days }

    for i in unit.grade_values
      graded_tasks = ahead_tasks.select { |ts| ts[:task_definition].target_grade == i }

      graded_tasks.each do |ts|
        result << { task_definition: ts[:task_definition], status: ts[:status], reason: :ahead }
      end

      return result.slice(0..4) if result.count >= 5
    end

    result.slice(0..4)
  end

  def should_revert_to_pass
    return false unless self.target_grade > 0

    to_target = lambda { |ts| ts[:task].nil? ? ts[:task_definition].target_date.to_date : ts[:task].due_date.to_date }

    task_states = task_definitions_and_status(0)
    overdue_tasks = task_states.select { |ts| to_target.call(ts) < Time.zone.today }

    # More than 2 pass tasks overdue
    return false unless overdue_tasks.count > 2

    # Oldest is more than 2 weeks past target
    return false unless (Time.zone.today - to_target.call(overdue_tasks.first)).to_i >= 14

    return true
  end

  def weeks_elapsed(date = nil)
    (days_elapsed(date) / 7.0).ceil
  end

  def days_elapsed(date = nil)
    date ||= reference_date
    (date - unit.start_date).to_i / 1.day
  end

  def weekly_completion_rate(date = nil)
    # Return a completion rate of 0.0 if the project is yet to have commenced
    return 0.0 if ready_or_complete_tasks.empty?

    date ||= reference_date

    weeks = weeks_elapsed(date)
    # Ensure at least one week
    weeks = 1 if weeks < 1

    completed_tasks_weight / weeks.to_f
  end

  def completed_tasks
    assigned_tasks.select(&:complete?)
  end

  def ready_or_complete_tasks
    assigned_tasks.select(&:ready_or_complete?)
  end

  def tasks_in_submitted_status
    assigned_tasks.select(&:submitted_status?)
  end

  def discuss_and_demonstrate_tasks
    tasks.select(&:discuss_or_demonstrate?)
  end

  #
  # get the weight of all tasks completed or marked as ready to assess
  #
  def completed_tasks_weight
    ready_or_complete_tasks.empty? ? 0.0 : ready_or_complete_tasks.map { |task| task.task_definition.weighting }.inject(:+)
  end

  def convert_hash_to_pct(hash, total)
    hash.each { |key, value| hash[key] = (hash[key] < 0.01 ? 0.0 : (value / total).signif(2)) }

    total = 0.0
    hash.each_value { |value| total += value }

    if total != 1.0
      dif = 1.0 - total
      hash.each do |key, value|
        if value > 0.0
          hash[key] = (hash[key] + dif).signif(2)
          break
        end
      end
    end
  end

  DEFAULT_TASK_STATS = {
    red_pct: 0,
    grey_pct: 1,
    aip_pct: 0,
    orange_pct: 0,
    dark_orange_pct: 0,
    blue_pct: 0,
    green_pct: 0,
    order_scale: 0
  }.freeze

  # Calculate the task stats text to send progress data back to the client
  # Total task counts must contain an array of the cummulative task counts (with none being 0)
  # Project task counts is an object with fail_count, complete_count etc for each status
  def self.create_task_stats_from(total_task_counts, project_task_counts, target_grade)
    # check there are tasks...
    if total_task_counts[target_grade] > 0
      # For each kind of task status... get counts of that status from the passed project stats
      (1..TaskStatus.count).each do |status_id|
        project_task_counts["#{TaskStatus.id_to_key(status_id)}_count"] = 0 if project_task_counts["#{TaskStatus.id_to_key(status_id)}_count"].nil?
      end

      red_pct = ((project_task_counts.fail_count + project_task_counts.feedback_exceeded_count + project_task_counts.time_exceeded_count) / total_task_counts[target_grade]).signif(2)
      orange_pct = (project_task_counts.working_on_it_count / total_task_counts[target_grade]).signif(2)
      dark_orange_pct = ((project_task_counts.redo_count + project_task_counts.need_help_count + project_task_counts.fix_and_resubmit_count) / total_task_counts[target_grade]).signif(2)
      green_pct = ((project_task_counts.discuss_count + project_task_counts.rediscuss_count + project_task_counts.attention_required_count + project_task_counts.demonstrate_count + project_task_counts.complete_count) / total_task_counts[target_grade]).signif(2)
      blue_pct = (project_task_counts.ready_for_feedback_count / total_task_counts[target_grade]).signif(2)
      aip_pct = (project_task_counts.assess_in_portfolio_count / total_task_counts[target_grade]).signif(2)
      grey_pct = (1 - red_pct - orange_pct - dark_orange_pct - green_pct - blue_pct - aip_pct).signif(2)

      order_scale = (green_pct * 100) + (blue_pct * 100) + ((orange_pct + dark_orange_pct) * 10) - red_pct
    else
      red_pct = 0
      orange_pct = 0
      dark_orange_pct = 0
      green_pct = 0
      blue_pct = 0
      aip_pct = 0
      grey_pct = 1
      order_scale = 0
    end

    {
      red_pct: red_pct,
      grey_pct: grey_pct,
      aip_pct: aip_pct,
      orange_pct: orange_pct,
      dark_orange_pct: dark_orange_pct,
      blue_pct: blue_pct,
      green_pct: green_pct,
      order_scale: order_scale
    }
  end

  def revert_overdue_tasks
    tasks.each do |task|
      next if task.submission_date.blank?

      if task.submitted_before_due? && (task.task_status == TaskStatus.assess_in_portfolio || task.task_status == TaskStatus.time_exceeded)
        task.update!(task_status: TaskStatus.ready_for_feedback)
        task.add_status_comment(unit.main_convenor.user, TaskStatus.ready_for_feedback)
      end
    end
  end

  # Recalculate the task stats for the project, and store in the
  # task_stats field
  def update_task_stats
    # generate SQL for columns that count the number of tasks per grade
    count_by_grade = unit.grade_values.map { |grade_id| "SUM(CASE WHEN target_grade <= #{grade_id} THEN 1 ELSE 0 END) AS count_#{grade_id}" }

    # Get the count of the total number of tasks less than each target grade
    task_count = unit
                 .task_definitions
                 .select(*count_by_grade) # create columns for each grade
                 .map do |r| # map to array
      unit.grade_values.index_with { |grade_id| r["count_#{grade_id}"].to_f || 0.0 }
    end
                 .first # there is only one row returned...

    # Generate SQL to get the count of each task status for the project
    sum_by_status = (1..TaskStatus.count).map do |status_id|
      "SUM(CASE WHEN tasks.task_status_id = #{status_id} THEN 1 ELSE 0 END) AS #{TaskStatus.id_to_key(status_id)}_count"
    end

    # Get the assigned tasks (those where task grade <= target grade)
    # sum the task counts by status
    # and map to json from tasks stats
    # getting first... as there is only one row returned (the row with sums)
    result = assigned_tasks
             .select(*sum_by_status)
             .map { |t| Project.create_task_stats_from(task_count, t, target_grade) }
             .first

    # There may be no row however... in which case use the defaults
    if result.nil?
      result = DEFAULT_TASK_STATS
    else
      result
    end

    update(task_stats: result.to_json)
  end

  def assigned_task_defs_for_grade(target)
    unit.task_definitions.where('target_grade <= :grade', grade: target)
  end

  def assigned_task_defs
    assigned_task_defs_for_grade target_grade
  end

  def total_task_weight
    assigned_task_defs.map(&:weighting).inject(:+)
  end

  def remaining_days
    (unit.end_date - reference_date).to_i / 1.day
  end

  def in_progress?
    commenced? && !concluded?
  end

  def commenced?
    application_reference_date >= unit.start_date
  end

  def concluded?
    application_reference_date > unit.end_date
  end

  def last_task_completed
    completed_tasks.sort_by(&:completion_date).last
  end

  def matching_task(other_task)
    task_for_task_definition(other_task.task_definition)
  end

  def has_task_for_task_definition?(td)
    !tasks.where(task_definition: td).first.nil?
  end

  #
  # Get the status of a task, without creating it if it does not exist...
  #
  def status_for_task_definition(td)
    if has_task_for_task_definition? td
      task_for_task_definition(td).status
    else
      :not_started
    end
  end

  #
  # Get the task for the requested definition. This will create the
  # task if the task does not exist for this project.
  #
  def task_for_task_definition(td)
    logger.debug "Finding task #{td.abbreviation} for project #{log_details}"
    if td.module_source?
      return tasks.find_by(task_definition: td) || Task.for_module_student!(td, student)
    end

    return module_task_for_definition!(td) if td.module_task_definition_id?

    result = tasks.where(task_definition: td).first
    if result.nil?
      begin
        result = Task.create!(
          task_definition_id: td.id,
          project_id: id,
          task_status_id: 1
        )
        logger.info "Created task #{result.id} - #{td.abbreviation} for project #{log_details}"
        result.save
        tasks.push result
      rescue
        result = tasks.where(task_definition: td).first
      end
    end
    result
  end

  def module_task_for_definition!(definition)
    current = tasks.find_by(task_definition: definition)
    return current if current
    raise ActiveRecord::RecordNotFound unless module_progress_active?

    shared = Task.for_module_student!(definition.module_task_definition, student, except_project_id: id)
    link_module_task!(definition, shared) || raise(ActiveRecord::RecordNotFound)
  end
  private :module_task_for_definition!

  def link_module_task!(definition, shared, queue_stats: true)
    current = tasks.find_by(task_definition: definition)
    return ModuleTaskSync.resume!(current) if current&.module_progress_frozen_at
    return current if current

    shared.with_lock do
      next unless module_progress_active?

      placement = unit.task_definitions.lock.find_by(id: definition.id, module_task_definition_id: shared.task_definition_id)
      next unless placement

      current = tasks.lock.find_by(task_definition: placement)
      next current if current

      previous = tasks.lock.find_by(module_task_id: shared.id)
      previous.destroy! if previous && previous.task_definition.nil?

      linked = tasks.build(task_definition: placement)
      linked.initialize_from_module_task(shared)
      linked.save!
      # The worker acquires this project lock before counting, so it sees the committed link.
      with_lock { RefreshProjectTaskStatsJob.perform_async(id) } if queue_stats
      linked
    end
  end

  def group_for_groupset(gs)
    groups.where(group_set: gs).first
  end

  def group_membership_for_groupset(gs)
    group_memberships.joins(:group).where('groups.group_set_id = :id', id: gs).first
  end

  def create_weekly_summary_notification(summary_stats, middle_of_unit)
    did_revert_to_pass = false
    # TODO: refactor automatic target grade reset
    # if middle_of_unit && should_revert_to_pass && !portfolio_exists?
    #   self.target_grade = 0
    #   save
    #   did_revert_to_pass = true

    #   summary_stats[:revert_count] = summary_stats[:revert_count] + 1
    #   summary_stats[:revert][main_convenor_user] << self
    # end

    return unless NotificationSetting.for(student).weekly_summary_for?(unit)
    return if portfolio_exists? && !middle_of_unit

    data = WeeklySummaryNotificationBuilder.for_student(
      self,
      summary_stats,
      did_revert_to_pass: did_revert_to_pass
    )
    Notification.create_weekly_summary(recipient: student, unit: unit, project: self, data: data)
  end

  def archive_submissions(out)
    out.puts " - Archiving submissions for project #{id}"
    tasks.each(&:archive_submission)

    FileUtils.rm_f(portfolio_path) if portfolio_available
  end

  def add_staff_note(user, text, reply_to_id = nil, attachment: false)
    text = text.to_s.strip
    return nil if user.nil? || (text.empty? && !attachment)

    ln = staff_notes.last

    # don't add if duplicate note
    return if !attachment && ln && ln.user == user && ln.note == text

    note = StaffNote.create
    note.note = text
    note.user = user
    note.project = self
    note.reply_to_id = reply_to_id
    note.save!
    note
  end

  # TODO: env var for escalation attempts -- per unit setting? max_feedback_escalation_attempts

  def escalation_attempts_remaining
    3 - ModeratedTask.where(task: tasks, moderation_type: :escalation, outcome: [nil, 'upheld']).count
  end

  private

  def can_destroy?
    return true if tutorial_enrolments.count == 0

    errors.add :base, "Cannot delete project with enrolments"
    throw :abort
  end

  # A withdrawn student is no longer notified about the unit, so clear what is already waiting for them.
  def clear_notifications_on_withdrawal
    return if enrolled

    Notification.mark_read(Notification.where(recipient_id: user_id, project_id: id).unread)
  end

  # If someone withdraws from a unit, make sure they are removed from groups
  def check_withdraw_from_groups
    # return if enrolled was not changed... or we are now not enrolled
    return unless enrolled && !saved_change_to_enrolled[0] # 0 is the old value of enrolled before update

    group_memberships.each do |gm|
      next unless gm.active

      if gm.invalid? || gm.group.beyond_capacity?
        gm.update(active: false)
      end
    end
  end
end
