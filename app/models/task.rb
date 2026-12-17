# frozen_string_literal: true

require 'date'
require 'securerandom'

class Task < ApplicationRecord
  include ApplicationHelper
  include GradeHelper

  PREREQUISITE_STATUS_LEVELS = {
    ready_for_feedback: 1,
    assess_in_portfolio: 1,
    discuss: 2,
    rediscuss: 2,
    attention_required: 0,
    demonstrate: 2,
    complete: 3
  }.freeze

  attr_accessor :discussion_confirmed_for_transition

  #
  # Permissions around task data
  #
  def self.permissions
    # What can students do with tasks?
    student_role_permissions = [
      :get,
      :put,
      :get_submission,
      :make_submission,
      :delete_own_comment,
      :start_discussion,
      :get_discussion,
      :make_discussion_reply,
      :request_scorm_extension,
      :request_submission_access,
      # :request_extension -- depends on settings in unit. See specific_permission_hash method
      # :make_scorm_attempt -- depends on task def settings. See specific_permission_hash method
    ]
    # What can tutors do with tasks?
    tutor_role_permissions = [
      :get,
      :put,
      :get_submission,
      :make_submission,
      :delete_other_comment,
      :delete_own_comment,
      :view_plagiarism,
      :delete_plagiarism,
      :create_discussion,
      :delete_discussion,
      :get_discussion,
      :assess_extension,
      :assess_submission_access,
      :assess_scorm_extension,
      :request_extension,
      :request_scorm_extension
    ]
    # What can convenors do with tasks?
    convenor_role_permissions = [
      :get,
      :get_submission,
      :make_submission,
      :delete_other_comment,
      :delete_own_comment,
      :view_plagiarism,
      :delete_plagiarism,
      :get_discussion,
      :assess_extension,
      :assess_submission_access,
      :assess_scorm_extension,
      :request_extension,
      :request_scorm_extension
    ]
    # What can admins do with tasks?
    admin_role_permissions = [
      :get,
      :get_submission,
      :make_submission,
      :delete_own_comment,
      :view_plagiarism,
      :delete_plagiarism,
      :get_discussion
    ]
    # What can auditors do with tasks?
    auditor_role_permissions = [
      :get,
      :get_submission,
      :view_plagiarism,
      :get_discussion
    ]
    # What can nil users do with tasks?
    nil_role_permissions = []

    # Return permissions hash
    {
      student: student_role_permissions,
      tutor: tutor_role_permissions,
      convenor: convenor_role_permissions,
      admin: admin_role_permissions,
      auditor: auditor_role_permissions,
      nil: nil_role_permissions
    }
  end

  def role_for(user)
    project_role = project.user_role(user)
    return project_role unless project_role.nil?

    logger.debug "Getting role for user #{user.id unless user.nil?}: #{task_definition.abbreviation} #{task_definition.group_set}"
    # check for group member
    if group_task?
      logger.debug 'Checking group'
      if group && group.has_user(user)
        return :group_member
      else
        return nil
      end
    end
  end

  # Used to adjust the request extension permission in units that do not
  # allow students to request extensions and the make scorm attempt permission
  def specific_permission_hash(role, perm_hash, _other)
    result = perm_hash[role] unless perm_hash.nil?
    if result && role == :student && !module_source? && unit.allow_student_extension_requests
      result << :request_extension
    end
    if result && role == :student && task_definition.scorm_enabled
      result << :make_scorm_attempt
    end
    result
  end

  # Delete action - before dependent association
  before_destroy :preserve_module_progress, prepend: true
  before_destroy :delete_associated_files, unless: :shared_task

  # Model associations
  belongs_to :task_definition, optional: false       # Foreign key
  belongs_to :project, optional: false               # Foreign key
  belongs_to :task_status, optional: false           # Foreign key
  belongs_to :group_submission, optional: true
  belongs_to :shared_task, class_name: 'Task', optional: true, inverse_of: :module_placements
  has_many :module_placements, class_name: 'Task', foreign_key: :shared_task_id,
           inverse_of: :shared_task, dependent: :restrict_with_error

  has_one :unit, through: :project
  has_one :moderated_task, dependent: :destroy
  has_one :overflow_task_claim, dependent: :destroy

  has_many :comments, class_name: 'TaskComment', dependent: :destroy, inverse_of: :task
  has_many :comment_read_cursors, dependent: :destroy, inverse_of: :task
  has_many :task_similarities, class_name: 'TaskSimilarity', dependent: :destroy, inverse_of: :task
  has_many :reverse_jplag_similarities, class_name: 'JplagTaskSimilarity', dependent: :destroy, inverse_of: :other_task, foreign_key: 'other_task_id'
  has_many :reverse_moss_similarities, class_name: 'MossTaskSimilarity', dependent: :destroy, inverse_of: :other_task, foreign_key: 'other_task_id'
  has_many :task_engagements, dependent: :destroy
  has_many :task_submissions, dependent: :destroy
  has_many :skill_evidences, dependent: :destroy
  has_many :submission_histories, dependent: :destroy
  has_many :overseer_assessments, dependent: :destroy
  has_many :tii_submissions, dependent: :destroy
  has_many :test_attempts, dependent: :destroy
  has_many :session_activities, dependent: :destroy
  has_many :notifications, dependent: :destroy

  delegate :unit, to: :project
  delegate :student, to: :project
  delegate :upload_requirements, to: :task_definition
  delegate :name, to: :task_definition
  delegate :target_date, to: :task_definition
  delegate :update_task_stats, to: :project

  # Upload requirement keys the tutor asked the student to replace when marking the task
  # Fix and Resubmit. Empty means any changed file will do.
  serialize :resubmit_file_keys, type: Array, coder: JSON

  before_save :set_discuss_timeout_tracking, if: :will_save_change_to_task_status_id?
  before_validation :attach_shared_task, if: -> { shared_task_id.nil? && task_definition&.module_task_definition_id.present? && project.present? }
  after_update :update_task_stats, if: -> { saved_change_to_task_status_id? && !module_source? }
  after_update :sync_shared_task, if: :shared_task_state_changed?
  after_update :endorse_skill_evidence_on_completion, if: :saved_change_to_task_status_id?
  after_commit :broadcast_status_change, on: :update, if: :saved_change_to_task_status_id?

  validates :task_definition_id, uniqueness: { scope: :project,
                                               message: 'must be unique within the project' }

  validate :must_have_quality_pts, if: :for_definition_with_quality?

  validate :extensions_must_end_with_due_date, if: -> { has_requested_extension? && !unit.allow_flexible_dates }

  validate :shared_task_matches_source, if: :will_save_change_to_shared_task_id?
  validate :preserve_historical_module_progress, if: :shared_task_id?

  validate :prevent_complete_if_assess_in_portfolio_only
  validate :prevent_complete_if_requires_discussion
  validate :require_verified_skill_claims, if: :will_save_change_to_task_status_id?
  validate :prevent_feedback_exceeed_if_assess_in_portfolio_enabled
  validate :prevent_time_exceeed_if_assess_in_portfolio_enabled

  include TaskTiiModule

  def module_source?
    task_definition&.module_source?
  end

  def self.for_module_student!(definition, student, except_project_id: nil)
    storage_project = Project.for_module_student!(definition.unit, student)
    shared = begin
      storage_project.tasks.find_or_create_by!(task_definition: definition) { |task| task.task_status = TaskStatus.not_started }
    rescue ActiveRecord::RecordInvalid => e
      raise unless e.record.is_a?(Task) && e.record.errors.of_kind?(:task_definition_id, :taken)

      storage_project.tasks.lock.find_by!(task_definition: definition)
    end
    shared.link_enrolled_module_projects!(except_project_id: except_project_id)
    shared
  end

  def attach_shared_task
    unless project.module_progress_active?
      errors.add(:base, ModuleTaskSync::READ_ONLY_MESSAGE)
      return
    end

    shared = Task.for_module_student!(task_definition.module_task_definition, student, except_project_id: project_id)
    shared.lock! if new_record?
    initialize_from_shared_task(shared)
  end

  def initialize_from_shared_task(shared)
    self.shared_task = shared
    return unless new_record?

    self.submission_date = shared.submission_date
    self.file_uploaded_at = shared.file_uploaded_at
    self.task_status = shared.submitted_status? && !shared.complete? ? TaskStatus.fix_and_resubmit : shared.task_status
    self.completion_date = shared.completion_date
    self.quality_pts = shared.quality_pts
    self.assessment_date = shared.assessment_date
    self.times_assessed = shared.times_assessed
  end

  def link_enrolled_module_projects!(except_project_id:)
    projects_by_unit = Project.active_for_modules.where(user_id: project.user_id).where.not(id: except_project_id).index_by(&:unit_id)
    task_definition.module_placements.where(unit_id: projects_by_unit.keys).find_each do |placement|
      projects_by_unit.fetch(placement.unit_id).link_module_task!(placement, self)
    end
  end

  def shared_task_matches_source
    definition = task_definition&.module_task_definition
    return if definition && shared_task&.task_definition_id == definition.id && shared_task.student == student

    errors.add(:shared_task, 'must belong to this student and the source task definition')
  end

  def shared_task_state_changed?
    module_work? && (@submitted_at_for_module_sync.present? || saved_change_to_task_status_id? || saved_change_to_submission_date? ||
      saved_change_to_completion_date? || saved_change_to_quality_pts? ||
      saved_change_to_assessment_date? || saved_change_to_times_assessed?)
  end

  def sync_shared_task
    ModuleTaskSync.from_task!(self, submitted_at: @submitted_at_for_module_sync)
  end

  def preserve_module_progress
    return unless module_source?

    errors.add(:base, 'Cannot delete shared module progress')
    throw :abort
  end

  def shared_work_task
    shared_task || self
  end

  def module_work?
    shared_task_id.present? || module_source?
  end

  def historical_module_task?
    shared_task_id? && (module_progress_frozen_at? || !project.module_progress_active?)
  end

  def preserve_historical_module_progress
    return unless new_record? || will_save_change_to_task_status_id? || will_save_change_to_submission_date? || will_save_change_to_grade? ||
                  will_save_change_to_file_uploaded_at? || ModuleTaskSync::PROGRESS_FIELDS.any? { |field| will_save_change_to_attribute?(field) }

    errors.add(:base, ModuleTaskSync::READ_ONLY_MESSAGE) if historical_module_task?
  end

  def submission_records
    shared_work_task.task_submissions
  end

  # Keep the association local for dependent destruction. Removing a teaching
  # placement must never destroy the student's shared evidence.
  def effective_skill_evidences
    module_progress_frozen_at? ? skill_evidences : shared_work_task.skill_evidences
  end

  def skill_evidence_owner_id
    module_progress_frozen_at? ? id : shared_task_id || id
  end

  def related_test_attempts
    shared_work_task.test_attempts
  end

  def effective_scorm_extensions
    shared_work_task.scorm_extensions
  end

  def prevent_complete_if_assess_in_portfolio_only
    return if new_record? && shared_task&.task_status == TaskStatus.complete

    if task_definition&.assess_in_portfolio_only && task_status == TaskStatus.complete
      errors.add(:task_status, "cannot be 'complete' if task is to be assessed in portfolio only")
    end
  end

  def prevent_complete_if_requires_discussion
    return if new_record? && shared_task&.task_status == TaskStatus.complete

    if task_definition&.requires_discussion && task_status == TaskStatus.complete &&
       !has_discussed_in_class_comment? && !discussion_confirmed_for_transition
      errors.add(:task_status, "cannot be 'complete' until task has been discussed in class")
    end
  end

  def require_verified_skill_claims(target = task_status)
    return true unless [TaskStatus.discuss, TaskStatus.complete].include?(target)
    return true if @applying_batch_feedback || @applying_overseer_status || (new_record? && shared_task_id?)
    return true unless effective_skill_evidences.current.unverified.exists?

    errors.add(:base, 'You must review the student-selected skills first.')
    false
  end

  def prevent_feedback_exceeed_if_assess_in_portfolio_enabled
    if (unit.mark_late_submissions_as_assess_in_portfolio || task_definition.assess_in_portfolio_only) && task_status == TaskStatus.feedback_exceeded
      errors.add(:task_status, "cannot be 'feedback_exceeded' if unit 'has tasks assessed in portolio' enabled")
    end
  end

  def prevent_time_exceeed_if_assess_in_portfolio_enabled
    if (unit.mark_late_submissions_as_assess_in_portfolio || task_definition.assess_in_portfolio_only) && task_status == TaskStatus.time_exceeded
      errors.add(:task_status, "cannot be 'time_exceeded' if unit 'has tasks assessed in portolio' enabled")
    end
  end

  def for_definition_with_quality?
    task_definition.has_stars?
  end

  def has_requested_extension?
    extensions != 0 && will_save_change_to_extensions? && extensions != extensions_in_database
  end

  def must_have_quality_pts
    return if new_record? && shared_task && quality_pts == shared_task.quality_pts

    if quality_pts.nil? || quality_pts < -1 || quality_pts > task_definition.max_quality_pts
      errors.add(:quality_pts, "must be between 0 and #{task_definition.max_quality_pts}")
    end
  end

  # Ensure that extensions do not exceed the defined due date
  def extensions_must_end_with_due_date
    # First check the raw extension date - but allow it to be up to a week later in case due date and target date are on different days
    if raw_extension_date - 7.days >= max_date_with_spec_con_days
      errors.add(:extensions, "have exceeded deadline for task. Work must be submitted within current timeframe. Work submitted after current due date will be assessed in the portfolio")
    end
  end

  def description
    "#{task_definition.abbreviation} for #{project.student.username}"
  end

  def all_comments
    return shared_task.comments if shared_task

    if group_submission.nil?
      comments
    else
      TaskComment.joins(:task).where('tasks.group_submission_id = :id', id: group_submission.id)
    end
  end

  # Shared feedback is visible across units, but only counts as activity where it was posted.
  def local_comments
    return comments unless shared_task_id?

    TaskComment.where(task_id: shared_task_id, commentable: self)
  end

  def mark_comments_as_read(user, comments)
    latest_comment_by_task = {}

    comments.each do |comment|
      next unless comment.requires_attention_for?(user)
      next if comment.user_id == user.id

      current = latest_comment_by_task[comment.task_id]
      latest_comment_by_task[comment.task_id] = comment if current.nil? || current.id < comment.id
    end

    latest_comment_by_task.each_value do |comment|
      comment.mark_as_read(user)
    end
  end

  def mark_comments_as_unread(user, comments)
    comments.each do |comment|
      comment.mark_as_unread(user)
    end
  end

  def comments_for_user(user)
    TaskComment
      .joins('JOIN users AS authors ON authors.id = task_comments.user_id')
      .joins('JOIN users AS recipients ON recipients.id = task_comments.recipient_id')
      .joins(
        "LEFT JOIN comment_read_cursors user_cursor " \
        "ON user_cursor.task_id = task_comments.task_id AND user_cursor.user_id = #{user.id.to_i}"
      )
      .joins(
        'LEFT JOIN comment_read_cursors recipient_cursor ' \
        'ON recipient_cursor.task_id = task_comments.task_id ' \
        'AND recipient_cursor.user_id = recipients.id'
      )
      .where('task_comments.task_id = :task_id', task_id: shared_work_task.id)
      .order('created_at ASC')
      .select(
        'task_comments.id AS id',
        'task_comments.comment AS comment',
        'task_comments.content_type AS content_type',
        'CASE WHEN user_cursor.last_read_comment_id IS NULL ' \
        'OR task_comments.id > user_cursor.last_read_comment_id THEN 1 ELSE 0 END AS is_new',
        'CASE WHEN task_comments.id <= recipient_cursor.last_read_comment_id ' \
        'THEN recipient_cursor.read_at ELSE NULL END AS recipient_read_time',
        'task_comments.created_at AS created_at',
        'authors.id AS author_id',
        'authors.first_name AS author_first_name',
        'authors.last_name AS author_last_name',
        'authors.email AS author_email',
        'recipients.id AS recipient_id',
        'recipients.first_name AS recipient_first_name',
        'recipients.last_name AS recipient_last_name',
        'recipients.email AS recipient_email',
        'task_comments.reply_to_id AS reply_to_id'
      )
  end

  def set_discuss_timeout_tracking
    self.moved_to_discuss_at = task_status_id == TaskStatus.discuss.id ? Time.zone.now : nil
    self.notified_discuss_warning_at = nil
    self.notified_discuss_expiry_at = nil
  end

  def current_task_similarities
    task_similarities.where(dismissed: false)
  end

  def self.for_unit(unit_id)
    Task.joins(:project).where('projects.unit_id = :unit_id', unit_id: unit_id)
  end

  def self.for_user(user)
    Task.joins(:project).where('projects.user_id = ?', user.id)
  end

  # Per-file limit in bytes, from DF_MAX_FILE_SIZE.
  def self.max_submission_file_size
    size = Doubtfire::Application.config.max_file_size.to_i
    size.positive? ? size : 10_000_000
  end

  def folder_exists_in_new?
    if shared_task || module_source?
      queue_directories = [FileHelper.student_work_dir(:new)]
      queue_directories.concat(Dir.glob(File.join(FileHelper.student_work_dir(:in_process), 'pid_*')))
      (shared_work_task.module_placements.ids + [shared_work_task.id]).any? do |task_id|
        queue_directories.any? { |directory| File.directory?(File.join(directory, task_id.to_s)) }
      end
    elsif group_task? && group_submission
      File.exist? File.join(FileHelper.student_work_dir(:new), group_submission.submitter_task.id.to_s)
    else
      File.exist? File.join(FileHelper.student_work_dir(:new), id.to_s)
    end
  end

  def folder_exists_in_process?
    if shared_task
      File.directory?(student_work_dir(:in_process, false))
    elsif group_task? && group_submission
      File.exist? File.join(FileHelper.student_work_dir(:in_process), group_submission.submitter_task.id.to_s)
    else
      File.exist? File.join(FileHelper.student_work_dir(:in_process), id.to_s)
    end
  end

  def processing_pdf?
    folder_exists_in_new? || folder_exists_in_process?
  end

  # Get the raw extension date - with extensions representing weeks
  def raw_extension_date
    target_date.to_date + extensions.weeks
  end

  def max_date_with_spec_con_days
    task_definition.due_date.to_date + project.spec_con_days.days
  end

  # Get the adjusted extension date, which ensures it is never past the due date
  def extension_date
    result = raw_extension_date
    max_date = max_date_with_spec_con_days
    return max_date if result > max_date && !unit.allow_flexible_dates

    return result
  end

  # The student can apply for an extension if the current extension date is
  # before the task's due date
  def can_apply_for_extension?
    !module_source? && raw_extension_date < max_date_with_spec_con_days
  end

  def tutor
    project.tutor_for(task_definition)
  end

  # Applying for an extension will create an extension comment
  def apply_for_extension(user, text, weeks)
    extension = ExtensionComment.create
    extension.task = self
    extension.extension_weeks = weeks
    extension.user = user
    extension.content_type = :extension
    extension.comment = text
    if weeks <= weeks_can_extend
      extension.recipient = tutor
    else
      extension.recipient = unit.main_convenor_user
    end
    extension.save!

    # Check and apply either auto extensions, or those requested by staff
    if (unit.auto_apply_extension_before_deadline && weeks <= weeks_can_extend) || role_for(user) == :tutor
      if role_for(user) == :tutor
        extension.assess_extension user, true, true
      else
        extension.assess_extension unit.main_convenor_user, true, true
      end
    end

    extension
  end

  def weeks_can_extend
    deadline = max_date_with_spec_con_days
    current_due = raw_extension_date

    diff = deadline - current_due
    (diff.to_f / 7).ceil
  end

  # Add an extension to the task
  def grant_extension(by_user, weeks)
    # Only used when extensions are allowed - not if the student manages the dates
    return if unit.allow_flexible_dates

    weeks_to_extend = [weeks, weeks_can_extend].min
    return false unless weeks_to_extend > 0

    if update(extensions: self.extensions + weeks_to_extend)
      # Was the task previously assessed as time exceeded? ... with the extension should this change?
      if self.task_status == TaskStatus.time_exceeded && submitted_before_due?
        update(task_status: TaskStatus.ready_for_feedback)
        add_status_comment(by_user, self.task_status)
      end

      return true
    else
      return false
    end
  end

  # Applying for a scorm extension will create a scorm extension comment
  def apply_for_scorm_extension(user, text)
    extension = ScormExtensionComment.create
    extension.task = self
    extension.user = user
    extension.content_type = :scorm_extension
    extension.comment = text
    extension.recipient = unit.main_convenor_user
    extension.save!

    # Check and apply those requested by staff
    if role_for(user) == :tutor
      extension.assess_scorm_extension user, true
    end

    extension
  end

  # Add a scorm extension to the task
  def grant_scorm_extension(by_user)
    if shared_task
      return shared_task.with_lock do
        shared_task.scorm_extensions = effective_scorm_extensions + task_definition.scorm_attempt_limit
        shared_task.save!(validate: false)
      end
    end

    update(scorm_extensions: scorm_extensions + task_definition.scorm_attempt_limit)
  end

  # Submission access is granted once a tutor has approved a request.
  def submission_access_granted?
    local_comments.where(type: 'SubmissionComment', submission_granted: true)
                  .where.not(submission_assessed_at: nil).exists?
  end

  # Submissions open on the configured date, or earlier with tutor approval.
  def submission_open?(on: Date.current)
    opens_on = task_definition.submission_opens_on
    opens_on.nil? || on >= opens_on || submission_access_granted?
  end

  # Check eligibility before creating a request.
  def can_apply_for_submission_access?
    submission_access_request_error.nil?
  end

  def submission_not_open_error
    return nil if submission_open?

    opens_on = task_definition.submission_opens_on
    "Submissions open on #{opens_on.strftime('%d %b %Y')}. Request submission access to submit early."
  end

  # Explain why the student cannot apply for early submission access.
  def submission_access_request_error
    return 'Only teaching staff can submit this task.' if task_definition.staff_managed_task
    prerequisite_error = unmet_prerequisite_error
    return prerequisite_error if prerequisite_error
    return 'Submissions are already open for this task.' if submission_open?
    if local_comments.where(type: 'SubmissionComment', submission_assessed_at: nil).exists?
      return 'A submission access request is already awaiting assessment.'
    end

    nil
  end

  # Applying for submission access will create a submission comment
  def apply_for_submission_access(user, text)
    submission = SubmissionComment.create
    submission.task = self
    submission.user = user
    submission.content_type = :submission
    submission.comment = text
    submission.recipient = tutor
    submission.save!

    submission
  end

  def due_date
    return target_date if extensions == 0

    return extension_date
  end

  def local_due_date
    if unit.allow_flexible_dates
      return target_due_date if target_due_date.present?

      grade_target_date = task_definition.grade_target_date(project.target_grade)
      return grade_target_date if grade_target_date.present?
    end

    due_date
  end

  def local_start_date
    if unit.allow_flexible_dates
      return target_start_date if target_start_date.present?

      grade_start_date = task_definition.grade_start_date(project.target_grade)
      return grade_start_date if grade_start_date.present?
    end

    return task_definition.start_date + extensions.weeks if extensions.negative?

    task_definition.start_date
  end

  def days_awaiting_feedback(now_time = Time.zone.now)
    return 0 if submission_date.blank?

    submission_time = submission_date.to_f
    current_time = now_time.to_f
    return 0 if current_time <= submission_time

    teaching_breaks = effective_teaching_breaks
    paused_seconds = break_overlap_seconds(submission_time, current_time, teaching_breaks)

    ([0, current_time - submission_time - paused_seconds].max / 1.day).floor
  end

  def discuss_timeout_elapsed_days(now_time = Time.zone.now, teaching_breaks: nil)
    return 0 if moved_to_discuss_at.blank?

    discussion_time = moved_to_discuss_at.to_f
    current_time = now_time.to_f
    return 0 if current_time <= discussion_time

    teaching_breaks ||= effective_teaching_breaks
    paused_seconds = break_overlap_seconds(discussion_time, current_time, teaching_breaks)

    ([0, current_time - discussion_time - paused_seconds].max / 1.day).floor
  end

  def discuss_timeout_expiry_at(timeout_days = unit.discuss_timeout_expire_days, teaching_breaks: nil)
    return nil if moved_to_discuss_at.blank?

    deadline = moved_to_discuss_at + timeout_days.days
    teaching_breaks ||= effective_teaching_breaks

    teaching_breaks.sort_by(&:start_date).each do |teaching_break|
      break_start = teaching_break.start_date
      break_end = break_start + teaching_break.number_of_days.to_i.days
      next if break_end <= moved_to_discuss_at || break_start >= deadline

      deadline += break_end - [break_start, moved_to_discuss_at].max
    end

    deadline.end_of_day
  end

  def discuss_timeout_expiry_date(timeout_days = unit.discuss_timeout_expire_days, teaching_breaks: nil)
    discuss_timeout_expiry_at(timeout_days, teaching_breaks: teaching_breaks)&.to_date
  end

  # Excludes any breaks that would otherwise "pause" feedback
  def calendar_days_awaiting_feedback(now_time = Time.zone.now)
    return 0 if submission_date.blank?

    [0, (now_time.to_date - submission_date.to_date).to_i].max
  end

  def effective_teaching_breaks
    unit&.teaching_period&.breaks_for(project&.campus) || []
  end

  def complete?
    status == :complete
  end

  def discuss_or_demonstrate?
    [:discuss, :rediscuss, :demonstrate].include?(status)
  end

  def discuss?
    [:discuss, :rediscuss].include?(status)
  end

  def demonstrate?
    status == :demonstrate
  end

  def fail?
    status == :fail
  end

  def task_submission_closed?
    complete? || discuss_or_demonstrate? || feedback_exceeded? || fail?
  end

  def ready_for_feedback?
    status == :ready_for_feedback
  end

  def ready_or_complete?
    [:complete, :discuss, :rediscuss, :demonstrate, :ready_for_feedback, :assess_in_portfolio].include? status
  end

  def unmet_prerequisite_error
    task_definition.task_prerequisites.each do |prerequisite|
      next if prerequisite.met_for?(project)

      prereq_td = prerequisite.prerequisite
      minimum_status = TaskStatus.find(prerequisite.task_status_id)
      verb = case minimum_status
             when TaskStatus.complete then 'completed'
             when TaskStatus.discuss then 'discussed'
             when TaskStatus.rediscuss then 'rediscussed'
             when TaskStatus.demonstrate then 'demonstrated'
             when TaskStatus.ready_for_feedback then 'submitted'
             end

      return "Cannot submit this task until prerequisite '#{prereq_td.abbreviation}' has been #{verb}"
    end

    nil
  end

  def submitted_status?
    [:working_on_it, :not_started, :fix_and_resubmit, :redo, :need_help].exclude? status
  end

  def fix_and_resubmit?
    status == :fix_and_resubmit
  end

  def feedback_exceeded?
    status == :feedback_exceeded
  end

  def redo?
    status == :redo
  end

  def need_help?
    status == :need_help
  end

  def working_on_it?
    status == :working_on_it
  end

  def reviewable?
    has_pdf && (ready_for_feedback? || need_help?)
  end

  def status
    task_status.status_key
  end

  def has_pdf
    !final_pdf_path.nil? && File.exist?(final_pdf_path) && !processing_pdf?
  end

  def log_details
    "#{id} - #{project.student.username}, #{project.unit.code}, #{task_definition.abbreviation}"
  end

  def group_task?
    !group_submission.nil? || !task_definition.group_set.nil?
  end

  def related_submission_histories
    return shared_task.submission_histories if shared_task

    return submission_histories unless group_submission

    SubmissionHistory.where(task_id: group_submission.tasks.select(:id))
  end

  def student_participant_ids
    return [project.user_id] if group_submission.nil?

    group_submission.projects.distinct.pluck(:user_id)
  end

  def student_participant?(user)
    user.present? && student_participant_ids.include?(user.id)
  end

  def active_overflow_task_claim
    claim = overflow_task_claim
    return nil unless claim

    threshold = 30.minutes.ago
    return claim if claim.created_at >= threshold

    claimant_id = claim.claimed_by_unit_role&.user_id
    claim if claimant_id && local_comments.exists?(user_id: claimant_id, created_at: threshold..)
  end

  def transition_assignment_allowed?(by_user, role, system_transition, status:)
    if historical_module_task?
      errors.add(:base, ModuleTaskSync::READ_ONLY_MESSAGE) if status
      return false
    end

    if shared_task_id? && !role.in?(%i[tutor admin]) &&
       [TaskStatus.ready_for_feedback, TaskStatus.assess_in_portfolio].include?(status) &&
       (opening_error = submission_not_open_error)
      errors.add(:task_status, opening_error)
      return false
    end

    return true if system_transition

    # Stream locking restricts who may assess the task, not who may submit it
    if task_definition.lock_assessments_to_tutorial_stream &&
       !role.in?([:student, :group_member]) &&
       task_definition.tutorial_stream.present?
      unit_role = unit.unit_role_for(by_user)
      return false unless task_definition.tutorial_stream.tutorials.any? { |tutorial| tutorial.unit_role == unit_role }
    end

    claim = active_overflow_task_claim
    return true if claim.blank?

    unit_role = unit.unit_role_for(by_user)
    unit_role.nil? || unit_role.id == claim.claimed_by_unit_role_id
  end

  def transition_feedback_check_required?(check_feedback, system_transition)
    check_feedback && !system_transition
  end

  # The files saved so far for this task's upload requirements. Group tasks share
  # one set for the whole group, the same way they share one submission.
  def working_files
    if group_task?
      current_group = group
      return SubmissionWorkingFile.none if current_group.nil?

      SubmissionWorkingFile.where(task_definition_id: task_definition_id, group_id: current_group.id)
    else
      SubmissionWorkingFile.where(task_definition_id: task_definition_id, project_id: project_id)
    end
  end

  # The upload requirement keys the tutor asked to be replaced, while the task is in
  # Fix and Resubmit. Empty when any changed file will do.
  def files_to_fix
    return [] unless fix_and_resubmit?

    Array(resubmit_file_keys) & upload_requirements.map { |req| req['key'] }
  end

  # Record which files the tutor wants replaced, on every task sharing this submission,
  # and tell the student which ones in the task's comments.
  # @param keys [Array<String>] upload requirement keys; empty means any changed file
  def request_files_to_fix!(keys, by_user)
    keys = Array(keys).map(&:to_s).uniq
    tasks_sharing_submission.each { |task| task.update!(resubmit_file_keys: keys) }
    return if keys.empty?

    names = upload_requirements.select { |req| keys.include?(req['key']) }.map { |req| req['name'] }
    add_text_comment(by_user, "Please replace #{names.to_sentence} before resubmitting.", attention_audience: :student)
  end

  # Forget the files to fix, once a resubmission has been accepted.
  def clear_files_to_fix!
    tasks_sharing_submission.each do |task|
      task.update!(resubmit_file_keys: []) if task.resubmit_file_keys.present?
    end
  end

  # This task, plus the other group members' tasks for group submissions.
  def tasks_sharing_submission
    group_submission ? group_submission.tasks.to_a : [self]
  end

  def group
    return nil unless group_task?

    # Cannot use group submission as group may change after submission
    # need to locate group via unit's groups
    project.groups.where(group_set_id: task_definition.group_set_id).first
  end

  def ensured_group_submission
    return nil unless group_task?
    return group_submission unless group_submission.nil?

    group.create_submission self, '', group.projects.map { |proj| { project: proj, pct: 100 / group.projects.count } }
  end

  def trigger_transition(trigger: '', by_user: nil, group_transition: false, quality: 1, recursive_fix: false,
                         check_feedback: false, system_transition: false, test_submission: false)
    if module_work? && Thread.current[:shared_task_transition_lock] != shared_work_task.id
      return with_shared_task_transition_lock do
        trigger_transition(trigger: trigger, by_user: by_user, group_transition: group_transition,
                           quality: quality, recursive_fix: recursive_fix, check_feedback: check_feedback,
                           system_transition: system_transition, test_submission: test_submission)
      end
    end

    #
    # Ensure that assessor is allowed to update the task in the indicated way
    #
    role = transition_role_for(by_user, system_transition)

    return nil if role.nil?

    status = TaskStatus.status_for_name(trigger)
    # Late submissions can still receive this status automatically in ModuleTaskSync.
    if status == TaskStatus.assess_in_portfolio && task_definition.module_task?
      errors.add(:base, 'Assess in Portfolio cannot be selected manually for learning module tasks.')
      return nil
    end

    student_transition = role.in?([:student, :group_member])
    return nil if student_transition && !student_transition_allowed?(status, test_submission: test_submission)
    return nil unless transition_assignment_allowed?(by_user, role, system_transition, status: status)
    return nil unless require_verified_skill_claims(status)

    #
    # State transitions based upon the trigger
    #
    case status
    when nil
      return nil
    when TaskStatus.ready_for_feedback
      # A staff status change without a new submission requeues the student's existing work.
      return reuse_existing_submission_for_feedback(by_user) if reuse_skill_submission?(role)

      submit(by_user, test_submission: test_submission)
    when TaskStatus.assess_in_portfolio
      assess_in_portfolio(by_user, student_transition: student_transition, test_submission: test_submission)
    when TaskStatus.not_started, TaskStatus.need_help, TaskStatus.working_on_it
      add_status_comment(by_user, status)
      engage status
    else
      if assessment_transition_allowed?(by_user, role, status)
        if shared_submission_already_assessed?
          errors.add(:task_status, 'this shared submission has already been assessed')
          return nil
        end

        if status == TaskStatus.complete && task_definition.requires_discussion &&
           !has_discussed_in_class_comment? && !discussion_confirmed_for_transition
          return nil
        end

        if status == TaskStatus.rediscuss && task_status != TaskStatus.discuss
          return nil
        end

        if transition_feedback_check_required?(check_feedback, system_transition)
          if status == TaskStatus.complete && !has_manual_feedback_since_first_ready_for_feedback?
            errors.add(:task_status, "cannot be moved to '#{status.name}' until feedback has been given")
            return nil
          end

          if [TaskStatus.fix_and_resubmit, TaskStatus.redo].include?(status) &&
             !has_recent_manual_feedback_from_tutor?(by_user)
            errors.add(:base, 'Before returning this submission, tell the student what they need to change.')
            return nil
          end
        end

        if task_definition.assess_in_portfolio_only
          # Block assess_in_portfolio_only tasks from being signed off as complete
          if status == TaskStatus.complete
            return nil
          end
        else
          # Can only be graded if task_def is not assess_in_portfolio_only
          if task_definition.max_quality_pts > 0
            case status
            when TaskStatus.complete, TaskStatus.discuss, TaskStatus.rediscuss, TaskStatus.demonstrate, TaskStatus.attention_required
              update(quality_pts: quality)
            end
          end
        end

        lc = shared_task ? all_comments.last : comments.last
        # Prevent duplicate status comments during feedback
        unless lc && lc.user == by_user && lc.comment == status.name && (lc.content_type != 'status' || lc.task_status == status)
          assess status, by_user, Time.zone.now, recursive_fix

          # Add a status comment for new assessments - only recorded on submitter's task in groups
          add_status_comment(by_user, status)
        end
      else
        return nil
      end
    end

    # if this is a status change of a group task -- and not already doing group update
    propagate_group_transition(trigger, by_user, quality) unless group_transition

    true
  end

  def transition_role_for(by_user, system_transition)
    return role_for(by_user) if module_source?

    system_transition && by_user.present? ? :tutor : role_for(by_user)
  end

  def propagate_group_transition(trigger, by_user, quality)
    return unless group_task?

    logger.debug "Group task transition for #{group_submission} set to status #{trigger} (id=#{id})"
    return if [TaskStatus.working_on_it, TaskStatus.need_help].include?(task_status)

    ensured_group_submission.propagate_transition self, trigger, by_user, quality
  end

  def with_shared_task_transition_lock
    previous_lock = Thread.current[:shared_task_transition_lock]
    shared_work_task.with_lock do
      Thread.current[:shared_task_transition_lock] = shared_work_task.id
      yield
    ensure
      Thread.current[:shared_task_transition_lock] = previous_lock
    end
  end

  # Reviews and marks must serialise with uploads through any placement.
  def with_assessment_lock(&)
    return with_lock(&) unless shared_task_id?

    with_shared_task_transition_lock do
      lock!
      yield
    end
  end

  def shared_submission_already_assessed?
    shared_task &&
      shared_task.task_submissions.order(:submission_time, :id).last&.assessment_time.present? &&
      [TaskStatus.ready_for_feedback, TaskStatus.time_exceeded, TaskStatus.assess_in_portfolio].include?(task_status)
  end

  # Overseer can set the configured outcome while a tutor's skill review is pending.
  def apply_overseer_status!(status)
    with_assessment_lock do
      # An assessment queued before closure can finish on the shared work.
      next shared_task.apply_overseer_status!(status) if historical_module_task?

      @applying_overseer_status = true
      update!(task_status: status)
    ensure
      @applying_overseer_status = false
    end
  end

  # Batch feedback sets the marking outcome without signing off student claims.
  def apply_batch_feedback!(by_user:, status:, grade:, quality:, comment:)
    with_assessment_lock do
      status_changed = task_status != status
      if status_changed
        @applying_batch_feedback = true
        changed = trigger_transition(trigger: status.status_key.to_s, by_user: by_user, quality: quality)
        unless changed && task_status == status
          raise errors.full_messages.to_sentence.presence || "Unable to update task status to '#{status.name}'."
        end

        grade_task(grade) if grade.present?
      end

      comment_added = comment.present? && shared_work_task.comments.last&.comment.to_s.strip != comment
      add_text_comment(by_user, comment) if comment_added
      [status_changed, comment_added]
    ensure
      @applying_batch_feedback = false
    end
  end

  def reuse_existing_submission_for_feedback(by_user)
    if shared_task && Thread.current[:shared_task_transition_lock] != shared_task_id
      return with_shared_task_transition_lock do
        reload
        reuse_existing_submission_for_feedback(by_user)
      end
    end

    related_tasks = group_submission ? group_submission.tasks.to_a : [self]
    eligible = related_tasks.all? do |task|
      role = task.role_for(by_user)
      role.in?([:tutor, :admin]) &&
        task.task_status != TaskStatus.ready_for_feedback &&
        task.submission_date.present? && (task.upload_requirements.blank? || task.has_pdf) &&
        task.transition_assignment_allowed?(by_user, role, false, status: TaskStatus.ready_for_feedback)
    end
    return nil unless eligible

    Task.transaction do
      if shared_task
        previous_submission = submission_records.order(:submission_time, :id).last
        if previous_submission.nil? || previous_submission.assessment_time.present?
          submission_records.create!(
            submission_time: previous_submission&.submission_time || submission_date,
            source_unit: previous_submission&.source_unit || unit
          )
        end
      end

      related_tasks.each do |task|
        task.engage TaskStatus.ready_for_feedback
        task.add_status_comment(by_user, TaskStatus.ready_for_feedback)
      end
    end

    true
  end

  def has_discussed_in_class_comment?
    all_comments.where(content_type: 'discussed_in_class').exists?
  end

  def has_manual_feedback_since_first_ready_for_feedback?
    first_ready_for_feedback_at = all_comments
                                  .where(content_type: 'status', task_status_id: TaskStatus.ready_for_feedback.id)
                                  .order(:created_at)
                                  .pick(:created_at)

    feedback_comments = all_comments
                        .where(content_type: %w[text audio image pdf discussion])
                        .where(user_id: unit.staff.select(:user_id))

    feedback_comments = feedback_comments.where('task_comments.created_at >= ?', first_ready_for_feedback_at) if first_ready_for_feedback_at

    feedback_comments.where.not("COALESCE(comment, '') LIKE ?", '**Automated Message:%').exists?
  end

  def has_recent_manual_feedback_from_tutor?(tutor)
    claimed_at = effective_skill_evidences.current.student_selected.maximum(:submitted_at)
    all_comments
      .where(content_type: %w[text audio image pdf discussion])
      .where(user: tutor)
      .where('task_comments.created_at >= ?', [10.minutes.ago, claimed_at].compact.max)
      .where.not("COALESCE(comment, '') LIKE ?", '**Automated Message:%')
      .exists?
  end

  def grade_desc
    grade_for(grade)
  end

  #
  # Tries to grade the task if it is a graded task
  #
  def grade_task(new_grade, ui = nil, grading_group = false)
    raise_error = lambda do |message|
      ui.error!({ 'error' => message }, 403) unless ui.nil?
      raise message
    end

    grade_map = unit.grade_definitions.to_h do |definition|
      [definition['abbreviation'].downcase, definition['value']]
    end
    if task_definition.is_graded
      if new_grade.nil?
        raise_error.call("No grade was supplied for a graded task (task id #{id})")
      else
        # validate (and convert if need be) new_grade
        unless new_grade.is_a?(String) || new_grade.is_a?(Integer)
          raise_error.call("New grade supplied to task is not a string or integer (task id #{id})")
        end
        if new_grade.is_a?(String)
          if grade_map.keys.include?(new_grade.downcase)
            # convert string representation to integer representation
            new_grade = grade_map[new_grade.downcase]
          else
            raise_error.call("New grade supplied to task is not a valid abbreviation (task id #{id})")
          end
        end
        unless new_grade.is_a?(Integer)
          raise_error.call("New grade supplied to task is not a valid integer (task id #{id})")
        end
        unless unit.assessment_grade_value?(new_grade)
          raise_error.call("Grade is not enabled for this unit (task id #{id})")
        end
        # propagate new grade to all OTHER group members
        if group_task? && !grading_group
          logger.debug "Grading a group submission to grade #{new_grade}"
          ensured_group_submission.propagate_grade self, new_grade, ui
        end

        # now update this task... (may be group task or individual...)
        logger.debug "Grading task #{id} in a group submission to grade #{new_grade}"
        update(grade: new_grade)
      end
    elsif grade?
      raise_error.call("Grade was supplied for a non-graded task (task id #{id})")
    end
  end

  def assess(task_status, assessor, assess_date = Time.zone.now, recursive_fix = false)
    # Set the task's status to the assessment outcome status
    # and flag it as no longer awaiting signoff
    self.task_status = task_status

    # Ensure it has a submission date
    self.submission_date = assess_date if submission_date.nil?

    # Set the assessment date and update the times assessed
    if assessment_date.nil? || assessment_date < submission_date
      # only a new assessment if it was submitted after last assessment
      self.times_assessed += 1
    end
    self.assessment_date = assess_date

    # Set the completion date of the task if it's been completed
    if ready_or_complete?
      self.completion_date = assess_date if completion_date.nil?
    else
      self.completion_date = nil

      # Grant an extension on fix if due date is within 1 week
      case task_status
      when TaskStatus.fix_and_resubmit, TaskStatus.discuss, TaskStatus.rediscuss, TaskStatus.demonstrate
        if to_same_day_anywhere_on_earth(due_date) < Time.zone.now + 7.days && can_apply_for_extension? && unit.extension_weeks_on_resubmit_request > 0
          grant_extension(assessor, unit.extension_weeks_on_resubmit_request)
        end
      end
    end

    # Save the task
    if save!
      if assessor == tutor && task_status != TaskStatus.time_exceeded && task_status != TaskStatus.assess_in_portfolio
        moderated_task = ModeratedTask.find_by(task: self)
        if moderated_task
          if moderated_task.assessor_id != tutor.id
            moderated_task.update!(assessor_id: tutor.id)
          end
        else
          sample_count = ModeratedTask.where(
            moderation_type: :first_feedback,
            assessor_id: tutor.id,
            task_definition: task_definition
          ).count

          if sample_count < 3
            mark_as_moderated(moderation_type: :first_feedback)
          end
        end
      end

      if task_status == TaskStatus.fix_and_resubmit && recursive_fix
        # Look for other submitted tasks from this student that has this task as a prerequisite
        # If they are ready for feedback, automatically assess them to fix and resubmit
        dependents = TaskPrerequisite.where(prerequisite_id: task_definition.id)
        dependents.each do |prereq|
          td = prereq.task_definition
          task = project.task_for_task_definition(td)

          # Avoid infinite loop
          next if task.id == id

          next unless task.task_status == TaskStatus.ready_for_feedback
          # Since we are calling this assess method again, we recursively check for more dependent tasks that need to be updated
          task.assess(TaskStatus.fix_and_resubmit, assessor, assess_date, recursive_fix)
          task.add_status_comment(assessor, TaskStatus.fix_and_resubmit)
          task.add_text_comment(
            assessor,
            "**Automated comment**: A prerequisite task was updated to Fix and Resubmit, so this task was updated as well. You may need to review and update the prerequisite before resubmitting.",
            attention_audience: :student
          )
        end
      end

      TaskEngagement.create!(task: self, engagement_time: Time.zone.now, engagement: task_status.name)

      # Grab the submission for the task if the user made one
      submission = submission_records.order(submission_time: :desc, id: :desc).first
      # Prepare the attributes of the submission
      submission_attributes = { assessment_time: assess_date, assessor: assessor, outcome: task_status.name }

      # Create or update the submission depending on whether one was made
      if submission.nil?
        submission_attributes[:submission_time] = assess_date
        submission_attributes[:source_unit] = unit if shared_task
        submission = submission_records.create!(submission_attributes)
      else
        # we have an existing submission
        if submission.assessment_time.nil?
          # and it hasn't been assessed yet...
          submission.update submission_attributes
          submission.save
        else
          # it was assessed... so lets create a new assessment
          submission_attributes[:submission_time] = submission.submission_time
          submission_attributes[:source_unit] = submission.source_unit if shared_task
          submission = submission_records.create!(submission_attributes)
        end
      end
    end
  end

  def engage(engagement_status)
    self.task_status = engagement_status

    if save!
      TaskEngagement.create!(task: self, engagement_time: Time.zone.now, engagement: task_status.name)
    end
  end

  def submitted_before_due?(submitted_at = submission_date)
    return true if due_date.blank?

    # When using flexible dates, we need to check against the deadline
    check_date = unit.allow_flexible_dates ? max_date_with_spec_con_days : due_date
    to_same_day_anywhere_on_earth(check_date) >= submitted_at
  end

  def feedback_available?(submitted_at = Time.current)
    task_status_id == TaskStatus.ready_for_feedback.id || submitted_before_due?(submitted_at)
  end

  #
  # A task has been submitted - update the status and record the submission
  # Default submission time to current time.
  #
  def submit(by_user, submit_date = Time.zone.now, test_submission: false)
    self.submission_date = submit_date unless ready_for_feedback? && submission_date.present?
    add_status_comment(by_user, TaskStatus.ready_for_feedback)

    # If it is submitted before the due date, or student has already made a submission before the due date
    if shared_task
      self.task_status = ModuleTaskSync.submission_status_for(self) unless ready_for_feedback?
      add_status_comment(tutor, task_status) unless ready_for_feedback?
    elsif feedback_available?(submission_date)
      self.task_status = TaskStatus.ready_for_feedback
    else
      if unit.mark_late_submissions_as_assess_in_portfolio || task_definition.assess_in_portfolio_only
        assess TaskStatus.assess_in_portfolio, by_user
      else
        assess TaskStatus.time_exceeded, by_user
      end
      add_status_comment(project.tutor_for(task_definition), self.task_status)
      grade_task(-1) if task_definition.is_graded? && self.grade.nil?
    end

    # A deadline can pass while the form is open. Accept late work without changing student claims.
    @student_claims = nil unless ready_for_feedback?
    record_submission!(submit_date)
    record_skill_evidence!(submit_date) unless test_submission
  end

  def with_student_claims(user, claims)
    return yield if claims.nil? || claims == []

    unless user == student && task_definition.student_skill_selection_enabled? && !group_task?
      raise SkillEvidence::InvalidClaim, 'Student skill claims are unavailable for this task.'
    end

    @student_claims = claims
    result = yield
    raise SkillEvidence::InvalidClaim, 'Skill claims require a new submission.' if @student_claims

    result
  ensure
    @student_claims = nil
  end

  def can_review_skill_claims?(reviewer)
    reviewer.present? && reviewer.id != project.user_id && AuthorisationHelpers.authorise?(reviewer, project, :assess) &&
      transition_assignment_allowed?(reviewer, role_for(reviewer), false, status: nil)
  end

  def verify_skill_claims!(reviewer, evidence_ids)
    with_assessment_lock do
      unless can_review_skill_claims?(reviewer)
        raise SkillEvidence::ReviewNotPermitted, 'You do not have permission to verify this submission.'
      end

      # A tutor can review outstanding claims after batch or Overseer completion.
      pending = if complete?
                  effective_skill_evidences.current.student_selected.where(endorsed_at: nil)
                else
                  effective_skill_evidences.current.unverified
                end.to_a
      if fix_and_resubmit? || redo? || pending.empty? || pending.map(&:id).sort != evidence_ids.sort
        raise SkillEvidence::InvalidClaim, 'The checklist does not match the current submission. Review the latest skills and try again.'
      end

      ModuleTaskSync.capture_inactive!(shared_task) if shared_task
      verified_at = Time.current
      pending.each do |claim|
        claim.update!(verified_by: reviewer, verified_at: verified_at) unless claim.verified_by_id && claim.verified_at
      end
      endorse_reviewed_skills!(verified_at) if complete?
      verified_at
    end
  end

  def record_skill_evidence!(submitted_at = Time.zone.now)
    return if module_source?
    raise SkillEvidence::InvalidClaim, ModuleTaskSync::READ_ONLY_MESSAGE if historical_module_task?

    if @student_claims && !ready_for_feedback?
      raise SkillEvidence::InvalidClaim, 'Choose Ready for Feedback to change your skill claims.'
    end

    mappings = task_definition.effective_skill_mappings.includes(:skill_level).to_h { |row| [row.skill_id, row.skill_level] }
    claims = @student_claims ? SkillEvidence.student_claims(@student_claims, mappings, project) : {}
    @student_claims = nil
    snapshot = mappings.transform_values { |level| { skill_level: level } }.merge(claims)

    SkillEvidence.transaction do
      ModuleTaskSync.capture_inactive!(shared_task) if shared_task
      evidence_rows = effective_skill_evidences
      previous = evidence_rows.where(superseded_at: nil).to_a
      previous_claims = previous.select { |row| row.archived_at.nil? && row.justification.present? }.index_by(&:skill_level_id)
      # Help, portfolio and late uploads must not silently remove a student's claims.
      next if previous_claims.any? && !ready_for_feedback?

      previous.each { |evidence| evidence.update!(superseded_at: submitted_at) }
      # Resubmitting while awaiting feedback can leave the status unchanged.
      if claims.any? || previous_claims.any? || (shared_task_id? && (snapshot.any? || previous.any?))
        ActiveRecord.after_all_transactions_commit { broadcast_group_event('skill_claims_changed') }
      end
      next if snapshot.empty?

      submission_key = SecureRandom.uuid
      # A higher claim supersedes its base level immediately. Keep the submitted
      # level for batch and automated marking, even if the mapping changes.
      mappings.slice(*claims.keys).each_value do |level|
        evidence_rows.create!(skill_level: level, submission_key: submission_key,
                              submitted_at: submitted_at, superseded_at: submitted_at)
      end
      snapshot.each_value do |attributes|
        evidence = evidence_rows.build(attributes.merge(submission_key: submission_key, submitted_at: submitted_at))
        evidence.retain_verification_from(previous_claims[evidence.skill_level_id])
        evidence.save!
      end
    end
  end

  def endorse_skill_evidence_on_completion
    # The initiating mark owns the award. Mirrored status updates share its rows.
    return if Thread.current[:module_task_sync_active] || task_status_id != TaskStatus.complete.id

    # Overseer changes the status without updating the date of the last manual mark.
    endorsed_at = @applying_overseer_status ? Time.current : (assessment_date || Time.current)
    if @applying_batch_feedback
      endorse_base_skills!(endorsed_at)
    else
      endorse_reviewed_skills!(endorsed_at)
    end
  end

  def record_submission!(submit_date)
    @submitted_at_for_module_sync = submit_date
    save!
    TaskEngagement.create!(task: self, engagement_time: Time.zone.now, engagement: task_status.name)
    return submission_records.create!(submission_time: submit_date, source_unit: unit) if shared_task

    submission = submission_records.order(:submission_time).reverse_order.first
    if submission&.submission_time && submit_date < submission.submission_time + 1.hour && submission.assessor.nil?
      submission.update!(submission_time: submit_date)
    else
      submission_records.create!(submission_time: submit_date)
    end
  ensure
    @submitted_at_for_module_sync = nil
  end
  private :record_submission!

  def assessed?
    redo? ||
      fix_and_resubmit? ||
      feedback_exceeded? ||
      fail? ||
      complete?
  end

  def weight
    task_definition.weighting.to_f
  end

  def add_text_comment(user, text, reply_to_id = nil, attention_audience: nil)
    text = text.strip
    return nil if user.nil? || text.nil? || text.empty?

    lc = all_comments.last

    # don't add if duplicate comment
    return if lc && lc.user == user && lc.comment == text

    ensured_group_submission if group_task? && group

    comment = TaskComment.create
    comment.task = self
    comment.user = user
    comment.comment = text
    comment.content_type = :text
    comment.recipient = comment_recipient(user)
    comment.reply_to_id = reply_to_id
    comment.attention_audience = attention_audience if attention_audience.present?
    comment.save!

    comment
  end

  def individual_task_or_submitter_of_group_task?
    return true if !group_task? # its individual
    return true if group.blank? # no group yet... so individual

    ensured_group_submission.submitted_by? self.project # return true if submitted by this project
  end

  def add_status_comment(current_user, status)
    return nil unless individual_task_or_submitter_of_group_task? # only record status comments on submitter task

    comment = TaskStatusComment.create
    comment.task = self
    comment.user = current_user
    comment.comment = status.name
    comment.task_status = status
    comment.recipient = comment_recipient(current_user)
    comment.save!

    comment
  end

  def broadcast_status_change
    TaskChannel.broadcast_event(self, 'status_changed')
  end

  # Group members share comments, unread counts and the submission PDF
  def broadcast_group_event(event)
    tasks = if shared_task || module_source?
              [shared_work_task, *shared_work_task.module_placements]
            elsif group_task? && group_submission
              group_submission.tasks
            else
              [self]
            end
    tasks.each { |task| TaskChannel.broadcast_event(task, event) }
  end

  def add_discussed_comment(current_user)
    comment = 'Discussed in class'

    lc = all_comments.last

    # don't add if duplicate comment
    return if lc && lc.user == current_user && lc.content_type == 'discussed_in_class' && lc.comment == comment

    discussed = TaskDiscussedComment.create
    discussed.task = self
    discussed.user = current_user
    discussed.comment = comment
    discussed.recipient = current_user == project.student ? project.tutor_for(task_definition) : project.student
    discussed.save!
    discussed
  end

  def add_discuss_timeout_comment(current_user, content_type, text)
    return nil unless individual_task_or_submitter_of_group_task?

    comment = DiscussTimeoutComment.create
    comment.task = self
    comment.user = current_user
    comment.comment = text
    comment.content_type = content_type
    comment.recipient = project.student
    comment.save!

    comment
  end

  def add_checked_in_comment(current_user)
    discussed = TaskCheckedInComment.create
    discussed.task = self
    discussed.user = current_user
    discussed.comment = "Checked In"
    discussed.recipient = current_user == project.student ? project.tutor_for(task_definition) : project.student
    discussed.save!
    discussed
  end

  def add_discussion_comment(user, prompts)
    # don't allow if group task.
    discussion = DiscussionComment.create
    discussion.task = self
    discussion.user = user
    discussion.content_type = :discussion
    discussion.recipient = project.student
    discussion.number_of_prompts = prompts.count
    discussion.save!

    prompts.each_with_index do |prompt, index|
      file_result = FileHelper.accept_file(prompt, "comment attachment discussion audio", "audio")
      raise "Comment attachment is not an audio file" unless file_result[:accepted]
      raise "Error attaching uploaded file." unless discussion.add_prompt(prompt, index)
    end

    discussion.mark_as_read(user)

    logger.info(discussion)
    return discussion
  end

  # TODO: Refactor to attachment comment (with inheritance on model)
  def add_comment_with_attachment(user, tempfile, reply_to_id = nil)
    ensured_group_submission if group_task? && group

    comment = TaskComment.create
    comment.task = self
    comment.user = user
    comment.reply_to_id = reply_to_id
    if FileHelper.accept_file(tempfile, "comment attachment audio test", "audio")[:accepted]
      comment.content_type = :audio
    elsif FileHelper.accept_file(tempfile, "comment attachment image test", "image")[:accepted]
      comment.content_type = :image
    elsif FileHelper.accept_file(tempfile, "comment attachment pdf", "document")[:accepted]
      comment.content_type = :pdf
    else
      raise "Unknown comment attachment type"
    end

    comment.recipient = comment_recipient(user)
    raise "Error attaching uploaded file." unless comment.add_attachment(tempfile)

    comment.save!
    comment
  end

  def add_feedback_review_request_comment(current_user)
    comment = 'Feedback Review Requested'

    lc = all_comments.last

    # don't add if duplicate comment
    return if lc && lc.user == current_user && lc.content_type == 'feedback_review_request' && lc.comment == comment

    request = TaskFeedbackReviewRequestComment.create
    request.task = self
    request.user = current_user
    request.comment = comment
    request.recipient = comment_recipient(current_user)
    request.save!
    request
  end

  def comment_recipient(author)
    return student if module_source? || author != student

    tutor
  end
  private :comment_recipient

  def last_comment
    all_comments.last
  end

  def last_comment_by(user)
    result = all_comments.where(user: user).last

    return '' if result.nil?

    result.comment
  end

  def has_comment_by(user)
    !last_comment_by(user).empty?
  end

  def is_last_comment_by?(user)
    last_comment = all_comments.last
    return false if last_comment.nil?

    last_comment.user == user
  end

  def last_comment_not_by(user)
    result = all_comments.where('user_id != :id', id: user.id).last

    return '' if result.nil?

    result.comment
  end

  def student_work_dir(type, create = true)
    if group_task?
      # New submissions need to use the path of this task
      if type == :new
        FileHelper.student_group_work_dir(type, group_submission, self, create)
      else
        FileHelper.student_group_work_dir(type, group_submission, group_submission.submitter_task, create)
      end
    else
      FileHelper.student_work_dir(type, self, create)
    end
  end

  def zip_file_path_for_done_task
    if group_task?
      if group_submission.nil?
        logger.warn("Missing group submission from task identified for task #{id}!") if file_uploaded_at
        "#{Doubtfire::Application.config.student_work_dir}/#{FileHelper.sanitized_path("#{project.unit.code}-#{project.unit.id}", project.student.username.to_s, 'done', id.to_s)[0..-1]}.zip"
      else
        "#{FileHelper.student_group_work_dir(:done, group_submission)[0..-2]}.zip"
      end
    else
      "#{student_work_dir(:done, false)[0..-2]}.zip"
    end
  end

  def extract_file_from_done(to_path, pattern, name_fn)
    zip_file = zip_file_path_for_done_task
    return false if zip_file.nil? || (!File.exist? zip_file)

    Zip::File.open(zip_file) do |zip|
      # Extract folders
      zip.each do |entry|
        # Extract to file/directory/symlink
        logger.debug "Extracting file from done: #{entry.name}"
        if entry.name_is_directory?
          dest = name_fn.call(self, to_path, entry.name)
          entry.extract(File.basename(dest), destination_directory: File.dirname(dest)) { true }
        end
      end
      zip.glob("**/#{pattern}").each do |entry|
        dest = name_fn.call(self, to_path, entry.name)
        entry.extract(File.basename(dest), destination_directory: File.dirname(dest)) { true }
      end
    end
  end

  def has_new_files?
    File.directory? student_work_dir(:new, false)
  end

  def has_done_file?
    File.file?(zip_file_path_for_done_task)
  end

  #
  # Compress the done files for a student - includes cover page and work uploaded
  #
  class ImageProcessingError < StandardError; end

  def compress_new_to_done(task_dir: student_work_dir(:new, false), zip_file_path: nil, rm_task_dir: true, rename_files: false)
    begin
      # Ensure that this task is the submitter task for a  group_task... otherwise
      # remove this submission
      raise "Multiple team member submissions received at the same time. Please ensure that only one member submits the task." if group_task? && self != group_submission.submitter_task

      zip_file = zip_file_path || zip_file_path_for_done_task
      return false if zip_file.nil? || (!Dir.exist? task_dir)

      # compress image files - convert to jpg
      image_files = Dir.entries(task_dir).select { |f| (f =~ /^\d{3}.(image)/) == 0 }
      image_files.each do |img|
        # Ensure all images in submissions are jpg
        dest_file = "#{task_dir}#{File.basename(img, ".*")}.jpg"
        unless FileHelper.compress_image_to_dest("#{task_dir}#{img}", dest_file, true)
          upload_name = upload_requirements[img.to_i]&.dig('name') || 'image'
          raise ImageProcessingError, "The image for '#{upload_name}' could not be processed. Export it as a smaller JPEG or PNG and resubmit the task."
        end

        # Cleanup unless the output was the same as the input
        FileUtils.rm("#{task_dir}#{img}") unless dest_file == "#{task_dir}#{img}"
      end

      input_files = Dir.entries(task_dir).select { |f| (f =~ /^\d{3}.(cover|document|code|image|zip|archive)/) == 0 }

      if input_files.length != task_definition.number_of_uploaded_files
        logger.error "Error processing task #{log_details} - missing files expected #{task_definition.number_of_uploaded_files} got #{input_files.length}"
        logger.error "Files found: #{input_files}"
        return false
      end

      identifier = shared_work_task.id.to_s
      archive_names = input_files.to_h do |in_file|
        final_name = in_file
        if rename_files
          index = in_file.to_i
          final_name = upload_requirements&.dig(index, 'name')
          unless TaskDefinition.valid_upload_requirement_filename?(final_name)
            raise ArgumentError, "Invalid upload requirement filename at index #{index}"
          end
        end
        [in_file, "#{identifier}/#{final_name}"]
      end

      logger.info "Creating new zip file for task #{id} in #{zip_file}"

      # We have what looks like a good submission, remove old zip
      FileUtils.rm_f(zip_file)

      # copy all files into zip
      zip_dir = File.dirname(zip_file)
      FileUtils.mkdir_p zip_dir

      Zip::File.open(zip_file, create: true) do |zip|
        zip.mkdir identifier
        archive_names.each do |in_file, archive_name|
          zip.add archive_name, "#{task_dir}#{in_file}"
        end
      end
    ensure
      FileUtils.rm_rf(task_dir) if rm_task_dir
    end

    true
  end

  def copy_done_to(path)
    FileUtils.cp zip_file_path_for_done_task, path
  end

  def clear_in_process
    in_process_dir = student_work_dir(:in_process, false)
    if Dir.exist? in_process_dir
      FileUtils.rm_rf in_process_dir
    end

  rescue StandardError => e
    logger.error "Error clearing in process directory for task #{log_details} - #{e.message}"
  end

  #
  # Move folder over from done -> new
  # Allowing task pdf to be recreated next time pdfs are generated
  #
  def move_done_to_new
    done = student_work_dir(:done, false)

    if Dir.exist? done
      new_task_dir = student_work_dir(:new, false)
      FileUtils.mkdir_p(new_task_dir)
      FileHelper.move_files(done, new_task_dir)
      true
    elsif FileHelper.move_compressed_task_to_new(self)
      true
    else
      false
    end
  end

  #
  # Move folder over from new or done -> in_process returns true on success
  #
  def move_files_to_in_process(source_folder = FileHelper.student_work_dir(:new))
    # find and clear out old dir
    in_process_dir = student_work_dir(:in_process, false)

    return false if in_process_dir.nil?

    if Dir.exist? in_process_dir
      # move all files to the enq dir
      FileUtils.rm Dir.glob('*', base: in_process_dir).map { |name| File.join(in_process_dir, name) }
    end

    # Zip new submission and store in done files (will remove from_dir) - ensure trailing /
    from_dir = File.join(source_folder, id.to_s) + "/"
    if Dir.exist?(from_dir)
      # Keep the shared task busy while compression removes the queued files.
      FileUtils.mkdir_p(in_process_dir) if shared_task || module_source?
      # save new files in done folder
      unless compress_new_to_done(task_dir: from_dir)
        logger.error "Error processing task #{log_details} - failed to compress new files"
        return false
      end
    end

    # Get the zip file path...
    zip_file = zip_file_path_for_done_task
    if zip_file && File.exist?(zip_file)
      # extract to root in process dir - as it contains the folder in the zip file
      extract_file_from_done FileHelper.student_work_dir(:in_process), '*', lambda { |_task, to_path, name|
        "#{to_path}#{name}"
      }
      return Dir.exist?(in_process_dir)
    else
      return false
    end
  end

  def move_files_on_abbreviation_change(old_abbreviation, new_abbreviation = task_definition.abbreviation)
    # Move files from old abbreviation to new abbreviation
    old_path = final_pdf_path(abbr: old_abbreviation)
    new_path = final_pdf_path(abbr: new_abbreviation, ignore_portfolio_evidence: true)

    return if old_path == new_path || !File.exist?(old_path)

    FileUtils.mv(old_path, new_path)
    update(portfolio_evidence: nil) unless portfolio_evidence.nil?
  end

  def __output_filename__(in_dir, idx, type)
    prefix = idx.to_s.rjust(3, '0')
    # Rename files with 000.type.* to 000-type-*
    result = Dir.glob("#{prefix}.#{type}.*", base: in_dir).first

    if !result.nil? && File.exist?(File.join(in_dir, result))
      FileUtils.mv File.join(in_dir, result), File.join(in_dir, "#{prefix}-#{type}#{FileHelper.file_extension(result)}")
    end
    result = Dir.glob("#{prefix}-#{type}.*", base: in_dir).first
    File.join(in_dir, result) unless result.nil?
  end

  def in_process_files_for_task(_is_retry)
    in_process_dir = student_work_dir(:in_process, false)
    return [] unless Dir.exist? in_process_dir

    result = []

    idx = 0
    upload_requirements.each do |file_req|
      output_filename = __output_filename__(in_process_dir, idx, file_req['type'])

      if output_filename.nil?
        idx += 1 # skip headers if present
        output_filename = __output_filename__(in_process_dir, idx, file_req['type'])
      end

      if output_filename.nil?
        logger.error "Error processing task #{log_details} - missing file #{file_req}"
        raise "File `#{file_req['name']}` missing from submission."
      else
        result << { path: output_filename, type: file_req['type'], truncated: false }

        idx += 1 # next file index
      end
    end

    result
  end

  class TaskAppController < ApplicationController
    include LatexHelper

    attr_accessor :task
    attr_accessor :submission_date
    attr_accessor :files
    attr_accessor :image_path
    attr_accessor :include_pax
    attr_accessor :is_retry
    attr_accessor :submitted_files_url

    def init(task, is_retry)
      @task = task
      @submission_date = task.submission_date || task.file_uploaded_at || task.submission_records.maximum(:submission_time)
      @files = task.in_process_files_for_task(is_retry)
      @image_path = LatexHelper::LATEX_ASSET_IMAGE_PATH
      @institution_name = Doubtfire::Application.config.institution[:name]
      @doubtfire_product_name = Doubtfire::Application.config.institution[:product_name]
      @include_pax = !is_retry
      @is_retry = is_retry
      @work_id = FileHelper.sanitized_path(
        "task-#{Time.current.strftime('%Y%m%d-%H%M')}-#{task.unit.code}-#{task.project.student.username}-#{task.task_definition.abbreviation}-#{task.id}-#{Process.pid}#{'-retry' if is_retry}-#{SecureRandom.hex(12)}"
      )
      host = Doubtfire::Application.config.institution[:host].to_s
      host = "http://#{host}" unless host.match?(%r{\Ahttps?://})
      host = host.sub(%r{/*\z}, '')
      @submitted_files_url = "#{host}/projects/#{task.project.id}/task_def_id/#{task.task_definition.id}/submission_files/download"
    end

    def make_pdf
      logger.debug 'Rendering PDF for a task, staging attachments.'
      generate_pdf(template: '/task/task_pdf') do
        @files.each do |file|
          next unless %w[image code document].include?(file[:type])

          file[:latex_path] = stage_latex_file(file[:path])
          staged_path = latex_host_path(file[:latex_path])
          if file[:type] == 'document'
            logger.debug "Running QPDF on staged file #{staged_path} before rendering."
            FileHelper.qpdf(staged_path)
          elsif file[:type] == 'code'
            FileHelper.ensure_utf8_code(staged_path, @is_retry)
            file[:truncated] = FileHelper.line_wrap(staged_path) unless File.extname(file[:path]) == '.ipynb'
          end
        end
      end
    end
  end

  def self.pygments_lang(extn)
    extn = extn.downcase
    if %w(pas pp).include?(extn) then 'pas'
    elsif ['cs'].include?(extn) then 'csharp'
    elsif %w(c h idc).include?(extn) then 'c'
    elsif ['cpp', 'hpp', 'c++', 'h++', 'cc', 'cxx', 'cp'].include?(extn) then 'cpp'
    elsif ['java'].include?(extn) then 'java'
    elsif %w(js json ts).include?(extn) then 'js'
    elsif ['html', 'rhtml', 'vue'].include?(extn) then 'html'
    elsif %w(css scss).include?(extn) then 'css'
    elsif ['rb'].include?(extn) then 'ruby'
    elsif ['coffee'].include?(extn) then 'coffeescript'
    elsif %w(yaml yml).include?(extn) then 'yaml'
    elsif ['xml'].include?(extn) then 'xml'
    elsif ['sql'].include?(extn) then 'sql'
    elsif ['vb'].include?(extn) then 'vbnet'
    elsif ['txt', 'md', 'rmd', 'rpres', 'hdl', 'asm', 'jack', 'hack', 'tst', 'cmp', 'vm', 'sh', 'bat', 'dat', 'csv', 'pml'].include?(extn) then 'text'
    elsif ['tex', 'rnw'].include?(extn) then 'tex'
    elsif ['py'].include?(extn) then 'python'
    elsif ['r'].include?(extn) then 'r'
    # requres unreleased pygments v2.18 https://pygments.org/docs/lexers/#pygments.lexers.c_like.PromelaLexer
    # elsif ['pml'].include?(extn) then 'promela'
    else extn
    end
  end

  def move_to_final_pdf_path
    if portfolio_evidence.present?
      # Move the portfolio evidence to the final pdf path
      if File.exist?(portfolio_evidence_path)
        new_path = final_pdf_path(ignore_portfolio_evidence: true)
        FileUtils.mv(portfolio_evidence_path, new_path)
      end
      update(portfolio_evidence: nil)
    end
  end

  def portfolio_evidence_path
    # Add the student work dir to the start of the portfolio evidence
    if unit.archived
      base = FileHelper.archive_root
    else
      base = FileHelper.student_work_dir
    end
    File.join(base, self.portfolio_evidence) if self.portfolio_evidence.present?
  end

  # The path to the PDF for this task's submission
  def final_pdf_path(abbr: nil, ignore_portfolio_evidence: false)
    result = if group_task?
               return nil if group_submission.nil? || group_submission.task_definition.nil?

               abbr = group_submission.task_definition.abbreviation if abbr.nil?

               File.join(
                 FileHelper.student_group_work_dir(:pdf, group_submission, task = nil, create = true),
                 FileHelper.sanitized_filename(FileHelper.sanitized_path("#{abbr}-#{group_submission.id}") + '.pdf')
               )
             else
               abbr = task_definition.abbreviation if abbr.nil?
               identifier = shared_work_task.id
               File.join(student_work_dir(:pdf), FileHelper.sanitized_filename(FileHelper.sanitized_path("#{abbr}-#{identifier}") + '.pdf'))
             end

    # see if we need to use the portfolio evidence
    if portfolio_evidence.present? && !ignore_portfolio_evidence
      evidence_loc = portfolio_evidence_path

      # Remove portfolio evidence if possible
      if evidence_loc == result || !File.exist?(evidence_loc)
        update(portfolio_evidence: nil)
      else
        result = evidence_loc
      end
    end

    result
  end

  # A custom error to capture the log message from the latex error
  class LatexError < StandardError
    attr_reader :log_message

    def initialize(log_message)
      super
      @log_message = log_message
    end
  end

  # Convert a submission to pdf - the source folder is the root folder in which the submission folder will be found (not the submission folder itself)
  def convert_submission_to_pdf(source_folder: FileHelper.student_work_dir(:new), log_to_stdout: true)
    logger.info "Converting task #{self.id} to pdf"
    pdf_generated = false

    begin
      unless move_files_to_in_process(source_folder)
        logger.error("Failed to move files for #{log_details} to in process")
        return false
      end

      converted_word_documents = convert_word_documents_to_pdf

      tac = TaskAppController.new
      tac.init(self, false)

      begin
        pdf_text = tac.make_pdf
      rescue => e
        # Try again...
        # Without newpax
        # Ensure latex aux file is removed
        # Dir.glob(Rails.root.join('tmp/rails-latex/**/input.aux')).each { |f| File.delete(f) }

        tac2 = TaskAppController.new
        tac2.init(self, true)

        begin
          pdf_text = tac2.make_pdf
        rescue => e2
          logger.error "Failed to create PDF for task #{log_details}. Error: #{e.message}"

          log_file = e.message.scan(/\/.*\.log/).first
          if log_file && File.exist?(log_file)
            log_message = File.read(log_file)

            # puts "log file is ... #{log_file}"
            if log_to_stdout
              # puts "exists"
              begin
                # rubocop:disable Rails/Output
                puts "--- Latex Log ---\n"
                puts log_message
                puts "---    End    ---\n\n"
                # rubocop:enable Rails/Output
              rescue
              end
            end
          end

          raise LatexError.new(log_message), 'Failed to convert your submission to PDF. Check code files submitted for invalid characters, that documents are valid PDFs or DOCX files, images are valid, and zip files are valid.'
        end
      end

      # Save the file... now using the full path!
      File.open(final_pdf_path, 'w') do |fout|
        fout.puts pdf_text
      end

      FileHelper.compress_pdf(final_pdf_path)

      logger.info("PDF created for task #{self.id}")

      # if the task is the draft learning summary task
      if task_definition_id == unit.draft_task_definition_id
        # if there is a learning summary, execute, if there isn't and a learning summary exists, don't execute
        if project.uses_draft_learning_summary || !project.learning_summary_report_exists?
          project.save_as_learning_summary_report final_pdf_path
        end
      end

      stage_word_document_previews(converted_word_documents)
      save
      pdf_generated = true
      return true
    rescue => e
      SubmissionHistory.clear_document_previews(self)
      trigger_transition trigger: 'fix', by_user: project.tutor_for(task_definition)
      comment = if e.is_a?(ImageProcessingError)
                  "**Automated Comment**: #{e.message}"
                else
                  "**Automated Comment**: Something went wrong with your submission. Check that code files do not contain invalid characters, documents are valid PDF or DOCX files, images are valid, and zip files are valid, then resubmit this task."
                end
      add_text_comment(
        project.tutor_for(task_definition),
        comment,
        attention_audience: :student
      )
      raise e
    ensure
      # Ensure latex aux file is removed - if broken will cause issues for next submission in sidekiq
      # Dir.glob(Rails.root.join('tmp/rails-latex/**/input.aux')).each { |f| File.delete(f) }

      clear_in_process
      # Sent after the in-process folder is cleared so clients can distinguish success from failure.
      broadcast_group_event(pdf_generated ? 'submission_processed' : 'submission_failed')
    end
  end

  def convert_word_documents_to_pdf
    in_process_dir = student_work_dir(:in_process, false)
    return [] unless Dir.exist?(in_process_dir)

    converted_documents = []

    Dir.glob(File.join(in_process_dir, '*-document.*')).each do |source_path|
      next unless FileHelper.word_document?(source_path)

      upload_index = File.basename(source_path).to_i
      destination_path = source_path.sub(/\.docx\z/i, '.pdf')
      FileHelper.convert_word_document_to_pdf(
        source_path,
        destination_path,
        work_id: FileHelper.gotenberg_work_id(
          unit_code: unit.code, kind: 'task', username: project.student.username, label: task_definition.abbreviation
        )
      )
      FileUtils.rm_f(source_path)
      converted_documents << { upload_index: upload_index, path: destination_path }
    end

    converted_documents
  end

  def stage_word_document_previews(converted_documents)
    converted_documents.each do |document|
      requirement = upload_requirements[document[:upload_index]]
      next unless requirement&.dig('submission_history') == true

      SubmissionHistory.stage_document_preview!(self, document[:upload_index], document[:path])
    end
  end

  #
  # The student has uploaded new work...
  #
  def create_submission_and_trigger_state_change(user, propagate = true, contributions = nil, trigger = 'ready_for_feedback', initial_task = nil,
                                                 test_submission: false)
    if module_work? && Thread.current[:shared_task_transition_lock] != shared_work_task.id
      return with_shared_task_transition_lock do
        create_submission_and_trigger_state_change(user, propagate, contributions, trigger, initial_task, test_submission: test_submission)
      end
    end
    raise SkillEvidence::InvalidClaim, ModuleTaskSync::READ_ONLY_MESSAGE if historical_module_task?

    if group_task? && propagate
      if contributions.nil? # even distribution
        contribs = group.projects.map { |proj| { project: proj, pct: 100 / group.projects.count, pts: 3 } }
      else
        contribs = contributions.map { |data| { project: Project.find(data[:project_id]), pct: data[:pct].to_i, pts: data[:pts].to_i } }
      end
      group_submission = group.create_submission self, "#{user.name} has submitted work", contribs
      group_submission.tasks.each do |task|
        task.create_submission_and_trigger_state_change(user, false, contributions, trigger, self, test_submission: test_submission)
      end
      reload
    else
      self.file_uploaded_at = Time.zone.now
      files_only = trigger == 'reupload_evidence'
      self.submission_date = file_uploaded_at unless files_only || (ready_for_feedback? && submission_date)

      # Only a new feedback request can reopen a reviewed submission.
      closed = task_submission_closed?
      reopen = closed && trigger == 'ready_for_feedback' && !test_submission && student_skill_task?
      if !files_only && (!closed || reopen)
        # Carry the submitter's extension into each member's submission before checking the deadline.
        if initial_task && %w[ready_for_feedback assess_in_portfolio].include?(trigger)
          self.extensions = [extensions, initial_task.extensions].max
        end

        # The upload already visits each group member, so do not propagate the transition again.
        transitioned = trigger_transition(trigger: trigger, by_user: user, group_transition: group_task?, test_submission: test_submission)
        if !transitioned && !test_submission && student_skill_task?
          raise SkillEvidence::InvalidClaim, 'This task does not allow a new submission.'
        end
        record_skill_evidence!(file_uploaded_at) if transitioned && need_help? && !test_submission
      end

      invalidate_submission_similarities

      save!
    end
  end

  def invalidate_submission_similarities
    task_ids = [id]
    if module_work?
      shared = shared_work_task
      ModuleTaskSync.capture_inactive!(shared)
      task_ids = [shared.id, *shared.module_placements.where(module_progress_frozen_at: nil).ids]
      # Only live placements participate in the new similarity scan.
      Task.where(id: task_ids).where.not(id: id).update_all(file_uploaded_at: file_uploaded_at) # rubocop:disable Rails/SkipsModelValidations
    end

    TaskSimilarity.where(task_id: task_ids).find_each(&:destroy!)
    TaskSimilarity.where(other_task_id: task_ids).find_each(&:destroy!)
  end
  private :invalidate_submission_similarities

  #
  # Moves submission into place
  # - from -- tmp upload files
  # - to "in_process" folder
  #
  # Checks to make sure that the files match what we expect
  #
  def accept_submission(current_user, files, ui, contributions, trigger, alignments, accepted_tii_eula: false, test_submission: false)
    if task_definition.staff_managed_task && [:student, :group_member].include?(role_for(current_user))
      ui.error!({ 'error' => 'Only teaching staff can upload a submission for this task.' }, 403)
    end

    submission_lock_target.with_lock do
    lock_module_placement_for_submission!(current_user, ui) if shared_task

    if trigger == 'reupload_evidence' && (!submitted_status? || (file_uploaded_at.nil? && !has_pdf))
      ui.error!({ 'error' => 'There is no submitted work to replace.' }, 409)
    end

    # Ensure there is not a submission already in process
    if processing_pdf?
      ui.error!({ 'error' => 'A submission is already being processed. Please wait for the current submission process to complete.' }, 403)
    end

    if SubmissionHistory.pending?(self)
      ui.error!({ 'error' => 'Submission history is still being created. Please wait before submitting again.' }, 403)
    end

    if !test_submission && (overseer_enabled? || task_definition.assessment_enabled) &&
       shared_work_task.overseer_assessments.where(status: OverseerAssessment.statuses[:pre_queued]).exists?
      ui.error!({ 'error' => 'A submission is already waiting for automated feedback. Please wait for the current Overseer job to complete before submitting again.' }, 403)
    end

    # Ensure all of the files are present
    if files.nil? || files.length != task_definition.number_of_uploaded_files
      ui.error!({ 'error' => 'Some files are missing from the submission upload' }, 403)
    end

    #
    # Ensure that each file in files has the following attributes:
    # id, name, filename, type, tempfile
    #
    files.each do |file|
      ui.error!({ 'error' => "Missing file data for '#{file[:name]}'" }, 403) if file[:id].nil? || file[:name].nil? || file[:filename].nil? || file[:type].nil? || file["tempfile"].nil?
    end

    # Ensure group if group task
    if group_task? && group.nil?
      ui.error!({ 'error' => 'You must be in a group to submit this task.' }, 403)
    end

    # Ensure not already submitted if group task
    if group_task? && group_submission && group_submission.processing_pdf? && group_submission.submitter_task != self
      ui.error!({ 'error' => "#{group_submission.submitter_task.project.student.name} has just submitted this task. Only one team member needs to submit this task, so check back soon to see what was uploaded." }, 403)
    end
    # file[:key]            = "file0"
    # file[:name]           = front end name for file
    # file["tempfile"].path  = actual file dir
    # file[:filename]       = their name for the file

    #
    # Confirm subtype categories using filemagic
    #
    files.each_with_index do |file, index|
      logger.debug "Accepting submission (file #{index + 1} of #{files.length}) - checking file type for #{file["tempfile"].path}"
      file_result = FileHelper.accept_file(file, file[:name], file[:type])
      unless file_result[:accepted]
        ui.error!({ 'error' => "'#{file[:name]}' is invalid: #{file_result[:msg]}" }, 403)
      end

      max_file_size = Task.max_submission_file_size
      size_in_mb = max_file_size / 1_000_000

      if File.size(file["tempfile"].path) > max_file_size
        ui.error!({ 'error' => "'#{file[:name]}' exceeds the #{size_in_mb}MB file limit. Try compressing or reformat and submit again." }, 403)
      end
    end

    # Record the student's comment before the status change, in the same transaction as the submission.
    yield if block_given?
    create_submission_and_trigger_state_change(current_user, true, contributions, trigger, test_submission: test_submission)

    #
    # Create student submission folder (<tmpdir>/doubtfire/new/<id>)
    #
    tmp_dir = File.join(Dir.tmpdir, 'doubtfire', 'new', id.to_s)
    logger.debug "Creating temporary directory for new submission at #{tmp_dir}"

    # ensure the dir exists
    FileUtils.mkdir_p(tmp_dir)

    #
    # Set portfolio_evidence_path to nil while it gets processed
    #
    if portfolio_evidence.present?
      FileUtils.rm_f(portfolio_evidence_path)
      update(portfolio_evidence: nil)
    end

    files.each_with_index.map do |file, idx|
      output_filename = File.join(tmp_dir, "#{idx.to_s.rjust(3, '0')}-#{file[:type]}#{FileHelper.file_extension(file[:filename])}")
      FileUtils.cp file["tempfile"].path, output_filename
    end

    #
    # Now copy over the temp directory over to the enqueued directory (in process)
    #
    enqueued_dir = File.join(FileHelper.student_work_dir(:new, nil, true), id.to_s)

    # Move files into place, deleting existing files if present.
    if not File.exist? enqueued_dir
      logger.debug "Creating student work new dir #{enqueued_dir}"
      FileUtils.mkdir_p enqueued_dir
    end

    # Move files into place
    logger.debug "Moving source files from #{tmp_dir} into #{enqueued_dir}"
    FileUtils.mv Dir.glob(File.join(tmp_dir, '*.*')), enqueued_dir, force: true

    # Delete the tmp dir
    logger.debug "Deleting student work dir: #{tmp_dir}"
    FileUtils.rm_rf tmp_dir

    logger.info "Submission accepted! Status for task #{id} is now #{trigger}"

    # Trigger processing of new submission - async
    if shared_task || module_source?
      ActiveRecord.after_all_transactions_commit do
        AcceptSubmissionJob.perform_async(id, current_user.id, accepted_tii_eula, test_submission)
      end
    else
      AcceptSubmissionJob.perform_async(id, current_user.id, accepted_tii_eula, test_submission)
    end
    end
  end

  def submission_lock_target
    shared_task || (group_task? ? group : self)
  end

  def lock_module_placement_for_submission!(current_user, ui)
    # Deletion checks the queue and stored work under this same definition lock.
    task_definition.lock!
    reload
    ui.error!({ error: ModuleTaskSync::READ_ONLY_MESSAGE }, 403) if historical_module_task?
    if !role_for(current_user).in?(%i[tutor admin]) && (opening_error = submission_not_open_error)
      ui.error!({ 'error' => opening_error }, 403)
    end
  end
  private :lock_module_placement_for_submission!

  # The name that should be used for the uploaded file (based on index of upload requirements)
  # @param idx The index of the upload requirement to get the filename for
  def filename_for_upload(idx)
    return nil unless idx >= 0 && idx < upload_requirements.length
    "#{upload_requirements[idx]['name']}#{extension_for_upload(idx)}"
  end

  # Keep the stored archive's numbered filenames for internal processing, but
  # expose the upload requirement names when staff download its contents.
  def download_filename_for(entry_name)
    relative_path = entry_name.split('/', 2).last || entry_name
    filename = File.basename(relative_path)
    match = /\A(?<index>\d{3})-(?<type>document|code|image|zip|archive)(?<extension>\..+)\z/.match(filename)
    return relative_path unless match

    requirement = upload_requirements[match[:index].to_i]
    return relative_path unless requirement && requirement['type'] == match[:type]

    extension = match[:extension]
    name = requirement['name'].to_s.strip
    return relative_path if name.empty?

    name = name[0...-extension.length] if name.downcase.end_with?(extension.downcase)
    renamed_file = "#{match[:index]}-#{FileHelper.sanitized_filename(name)}#{extension}"
    directory = File.dirname(relative_path)
    directory == '.' ? renamed_file : File.join(directory, renamed_file)
  end

  def downloadable_submission_zip_path
    source = zip_file_path_for_done_task
    return source unless source && File.file?(source)

    result = FileHelper.tmp_file("submission-#{id}-named.zip")
    if File.file?(result) && File.mtime(result) >= [File.mtime(source), task_definition.updated_at].max
      return result
    end

    partial_result = "#{result}.partial-#{SecureRandom.hex(8)}"
    begin
      Zip::OutputStream.open(partial_result) do |output_zip|
        Zip::File.open(source) do |submission_zip|
          submission_zip.each do |entry|
            next if entry.name_is_directory?

            renamed_entry = entry.dup
            renamed_entry.name = File.join(entry.name.split('/', 2).first, download_filename_for(entry.name))
            output_zip.copy_raw_entry(renamed_entry)
          end
        end
      end
      FileUtils.mv(partial_result, result)
    ensure
      FileUtils.rm_f(partial_result)
    end

    result
  end

  def extension_for_upload(idx)
    filename = filename_in_zip(idx)
    return nil if filename.nil?

    dot_idx = filename.index('.')
    return '' if dot_idx.nil?
    filename[dot_idx..-1]
  end

  def filename_in_zip(idx)
    path = FileHelper.zip_file_path_for_done_task(self)
    return nil unless File.exist? path
    return nil unless idx >= 0 && idx < upload_requirements.length

    type = upload_requirements[idx]['type']

    prefix = "#{shared_work_task.id}/"
    required_filename_start = "#{prefix}#{idx.to_s.rjust(3, '0')}-#{type}"

    Zip::File.open(path) do |zip_file|
      zip_file.each do |entry|
        next unless entry.name.starts_with?(required_filename_start)
        return entry.name.delete_prefix(prefix)
      end
    end

    nil
  end

  delegate :number_of_uploaded_files, :number_of_documents, :is_document?, :use_tii?, :tii_match_pct, to: :task_definition

  def read_file_from_done(idx)
    path = FileHelper.zip_file_path_for_done_task(self)
    return nil unless File.exist? path
    return nil unless idx >= 0 && idx < upload_requirements.length

    type = upload_requirements[idx]['type']

    required_filename_start = "#{shared_work_task.id}/#{idx.to_s.rjust(3, '0')}-#{type}"

    Zip::File.open(path) do |zip_file|
      zip_file.each do |entry|
        next unless entry.name.starts_with?(required_filename_start)

        result = ''
        # Read into memory
        entry.get_input_stream { |io| result = io.read }

        return result
      end
    end
    # we got to the end so no match
    nil
  end

  def archive_submission
    FileUtils.rm_f(final_pdf_path) if !shared_task && has_pdf
  end

  def overseer_enabled?
    return  unit.assessment_enabled &&
            task_definition.assessment_enabled &&
            # task_definition.has_task_assessment_script? &&
            (has_new_files? || has_done_file?)
  end

  def mark_as_moderated(moderation_type: :random_sample)
    moderated_task = ModeratedTask.find_by(task_id: id)
    if moderated_task.nil?
      ModeratedTask.create!({
                              task: self,
                              task_definition: task_definition,
                              assessor_id: tutor.id,
                              state: :open,
                              moderation_type: moderation_type,
                              last_moderated_date: Time.zone.now
                            })
    end
  end

  private

  def endorse_base_skills!(endorsed_at, skill_ids: nil)
    if @applying_batch_feedback && !effective_skill_evidences.exists?
      # Only use today's module mappings if the batch mark is the first record of work.
      return if shared_task_id? && !saved_change_to_submission_date?(from: nil)

      record_skill_evidence!(submission_date)
    end

    key = effective_skill_evidences.current.pick(:submission_key)
    return unless key

    snapshot = effective_skill_evidences.where(submission_key: key).includes(:skill_level).to_a
    snapshot.select! { |row| skill_ids.include?(row.skill_level.skill_id) } if skill_ids
    snapshot.each do |row|
      next if row.archived_at

      if row.justification.nil?
        row.update!(superseded_at: nil, endorsed_at: endorsed_at)
      elsif row.endorsed_at
        row.update!(endorsed_at: nil)
      end
    end
    restore_missing_base_levels!(snapshot, endorsed_at)
  end

  # Older submissions stored only the higher claim. Recover a displaced level
  # only when the staff mapping has been unchanged since that submission.
  def restore_missing_base_levels!(snapshot, endorsed_at)
    base, claims = snapshot.partition { |row| row.justification.nil? }
    missing = claims.reject(&:archived_at).index_by { |row| row.skill_level.skill_id }
    base.each { |row| missing.delete(row.skill_level.skill_id) }
    return if missing.empty?

    task_definition.effective_skill_mappings.where(skill_id: missing.keys).includes(:skill_level).find_each do |mapping|
      claim = missing.fetch(mapping.skill_id)
      next if mapping.updated_at > claim.submitted_at || mapping.skill_level.rank >= claim.skill_level.rank

      effective_skill_evidences.create!(submission_key: claim.submission_key, submitted_at: claim.submitted_at,
                                        skill_level: mapping.skill_level, endorsed_at: endorsed_at)
    end
  end

  def endorse_reviewed_skills!(endorsed_at)
    rows = effective_skill_evidences.current.includes(:skill_level).to_a
    # A resubmission can contain both previously signed claims and new ones.
    # Only fall back to the submitted staff level for the claims still awaiting review.
    pending, rows = rows.partition { |row| row.justification && (!row.verified_by_id || !row.verified_at) }
    if pending.any?
      endorse_base_skills!(endorsed_at, skill_ids: pending.to_set { |row| row.skill_level.skill_id })
    end

    claimed_skills = rows.filter_map { |row| row.skill_level.skill_id if row.justification.present? }.to_set
    rows.each do |row|
      if row.justification.nil? && claimed_skills.include?(row.skill_level.skill_id)
        # A later individual review replaces the batch award for this skill.
        row.update!(superseded_at: endorsed_at)
      elsif row.endorsed_at.nil?
        row.update!(endorsed_at: endorsed_at)
      end
    end
  end

  def student_skill_task?
    (task_definition.student_skill_selection_enabled? && !group_task?) || effective_skill_evidences.current.student_selected.exists?
  end

  def reuse_skill_submission?(role)
    role.in?([:tutor, :admin]) && (upload_requirements.blank? || @applying_batch_feedback) &&
      submission_date.present? && effective_skill_evidences.current.exists?
  end

  def student_transition_allowed?(target, test_submission:)
    return false if task_definition.staff_managed_task
    return false if task_definition.restrict_status_updates && task_status.in?(TaskStatus.staff_assigned_statuses)
    return true unless task_submission_closed?
    return false if test_submission || target != TaskStatus.ready_for_feedback || !student_skill_task?

    upload_requirements.blank? || will_save_change_to_file_uploaded_at?
  end

  def assessment_transition_allowed?(user, role, status)
    return true if role == :tutor

    # An administrator can assess a project without a tutor role in the unit.
    [TaskStatus.discuss, TaskStatus.complete, TaskStatus.fix_and_resubmit].include?(status) &&
      can_review_skill_claims?(user) && effective_skill_evidences.current.student_selected.exists?
  end

  def assess_in_portfolio(by_user, student_transition:, test_submission:)
    Task.transaction do
      add_status_comment(by_user, TaskStatus.assess_in_portfolio)
      engage TaskStatus.assess_in_portfolio
      next if test_submission

      # Staff and group status updates alone must preserve the original mappings.
      if saved_change_to_file_uploaded_at?
        record_skill_evidence!(file_uploaded_at)
      elsif student_transition && saved_change_to_task_status_id? &&
            task_definition.assess_in_portfolio_only? && upload_requirements.blank?
        record_skill_evidence!
      end
    end
  end

  def break_overlap_seconds(start_time, end_time, teaching_breaks)
    teaching_breaks.sum do |teaching_break|
      break_start = teaching_break.start_date.to_f
      break_duration = teaching_break.number_of_days.to_i.days
      break_end = break_start + break_duration

      next 0 unless break_start.finite? && break_duration.positive?

      overlap_start = [start_time, break_start].max
      overlap_end = [end_time, break_end].min

      [0, overlap_end - overlap_start].max
    end
  end

  def delete_associated_files
    if group_submission && group_submission.tasks.count <= 1
      group_submission.destroy
    else
      zip_file = zip_file_path_for_done_task

      FileUtils.rm(zip_file) if zip_file && File.exist?(zip_file)
      path = final_pdf_path
      FileUtils.rm(path) if path.present? && File.exist?(path)

      new_path = FileHelper.student_work_dir(:new, self, false)
      FileUtils.rm_rf(new_path) if new_path.present? && File.directory?(new_path)
    end
  end

  # Use the current DateTime to calculate a new DateTime for the last moment of the same
  # day anywhere on earth
  def to_same_day_anywhere_on_earth(date)
    DateTime.new(date.year, date.month, date.day, 23, 59, 59, '-12:00')
  end
end
