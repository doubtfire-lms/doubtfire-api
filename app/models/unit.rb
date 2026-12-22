# frozen_string_literal: true

require 'csv'
require 'bcrypt'
require 'digest'
require 'json'
require 'moss_ruby'
require 'csv_helper'
require 'grade_helper'
require 'securerandom'
require 'tmpdir'

class Unit < ApplicationRecord
  DEFAULT_GRADE_DEFINITIONS = [
    { 'id' => 'fail', 'value' => -1, 'label' => 'Fail', 'abbreviation' => 'F' },
    { 'id' => 'pass', 'value' => 0, 'label' => 'Pass', 'abbreviation' => 'P' },
    { 'id' => 'credit', 'value' => 1, 'label' => 'Credit', 'abbreviation' => 'C' },
    { 'id' => 'distinction', 'value' => 2, 'label' => 'Distinction', 'abbreviation' => 'D' },
    { 'id' => 'high-distinction', 'value' => 3, 'label' => 'High Distinction', 'abbreviation' => 'HD' }
  ].freeze

  include ApplicationHelper
  include FileHelper
  include MimeCheckHelpers
  include CsvHelper

  belongs_to :program_definition, optional: true, inverse_of: :programs
  belongs_to :program, class_name: 'Unit', optional: true, inverse_of: :child_units
  has_many :child_units, class_name: 'Unit', foreign_key: :program_id, inverse_of: :program, dependent: :restrict_with_error
  has_many :program_sync_links, dependent: :destroy

  before_destroy :require_program_unlink, prepend: true

  def require_program_unlink
    return unless program_id? || child_units.exists?

    errors.add(:base, 'Unlink child Units before deleting the Unit.')
    throw :abort
  end

  has_one :lms_integration, dependent: :destroy

  #
  # Permissions around unit data
  #
  def self.permissions
    # What can students do with units?
    student_role_permissions = [
      :get_unit
    ]
    # What can tutors do with units?
    tutor_role_permissions = [
      :get_unit,
      :get_students,
      :enrol_student,
      :provide_feedback,
      :download_stats,
      :download_unit_csv,
      :download_grades,
      :exceed_capacity,
      :get_los,
      :get_feedback_chips,
      :download_jplag_report,
      :get_marking_sessions,
      :get_tutor_times,
      :grant_extensions,
      :get_staff_notes
    ]

    # What can convenors do with units?
    convenor_role_permissions = [
      :get_unit,
      :get_students,
      :enrol_student,
      :upload_csv,
      :download_unit_csv,
      :update,
      :view_lms,
      :employ_staff,
      :grant_spec_con,
      :add_tutorial,
      :add_task_def,
      :provide_feedback,
      :provide_bulk_feedback,
      :view_staff_inbox,
      :change_project_enrolment,
      :download_stats,
      :download_overflow_stats,
      :download_grades,
      :download_jplag_report,
      :rollover_unit,
      :exceed_capacity,
      :perform_overseer_assessment_test,
      :get_los,
      :create_feedback_chips,
      :get_feedback_chips,
      :get_tutor_times,
      :get_tutor_times_summary,
      :view_convenor_dashboard,
      :get_marking_sessions,
      :upload_grades_csv,
      :upload_staff_notes_csv,
      :get_staff_notes,
      :capture_task_completion_snapshot,
      :manage_unit_content,
      :mannage_communications,
      :delete_engagement,
      :grant_extensions,
    ]

    # What can admin do with units?
    admin_role_permissions = [
      :get_unit,
      :get_students,
      :enrol_student,
      :upload_csv,
      :rollover_unit,
      :change_project_enrolment,
      :update,
      :view_lms,
      :employ_staff,
      :add_tutorial,
      :add_task_def,
      :download_stats,
      :download_overflow_stats,
      :download_unit_csv,
      :download_grades,
      :upload_grades_csv,
      :exceed_capacity,
      :get_los,
      :create_feedback_chips,
      :get_feedback_chips,
      :grant_spec_con,
      :download_jplag_report,
      :get_marking_sessions,
      :get_staff_notes,
      :upload_staff_notes_csv,
      :get_tutor_times,
      :get_tutor_times_summary,
      :view_convenor_dashboard,
      :view_staff_inbox,
      :provide_feedback,
      :perform_overseer_assessment_test,
      :capture_task_completion_snapshot,
      :delete_engagement,
      :manage_unit_content,
      :mannage_communications,
      :grant_extensions,
    ]

    # What can auditors do with units?
    auditor_role_permissions = [
      :get_unit,
      :get_students,
      :download_stats,
      :get_feedback_chips
    ]

    # What can other users do with units?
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
    return nil if user.nil?

    if convenors.where('unit_roles.user_id=:id', id: user.id).count == 1
      Role.convenor
    elsif tutors.where('unit_roles.user_id=:id', id: user.id).count == 1
      Role.tutor
    elsif student_role?(user)
      Role.student
    elsif user.has_auditor_capability? && !learning_module? &&
          start_date >= Time.zone.today - Doubtfire::Application.config.auditor_unit_access_years &&
          end_date < DateTime.now
      Role.auditor
    elsif user.has_admin_capability?
      Role.admin
    else
      nil
    end
  end

  def student_role?(user)
    return active_projects.exists?(user_id: user.id) unless learning_module?

    !user.has_admin_capability? && StudentLearningModules.new(user).visible?(id)
  end
  private :student_role?

  # Ensure before destroy is above relations - as this needs to clear main convenor before unit roles are deleted
  before_destroy do
    update(main_convenor_id: nil)
  end

  after_destroy :delete_associated_files

  after_update :move_files_on_code_change, if: :saved_change_to_code?
  after_update :propogate_date_changes_to_tasks, if: :saved_change_to_start_date?
  after_update :update_overdue_tasks_aip, if: :saved_change_to_mark_late_submissions_as_assess_in_portfolio?
  after_update :refresh_communication_schedule_caches, if: :saved_change_to_communication_schedule_inputs?
  after_update_commit :resume_module_progress, if: -> { saved_change_to_active? || saved_change_to_archived? || saved_change_to_teaching_period_id? }

  # Model associations.
  # When a Unit is destroyed, any TaskDefinitions, Tutorials, and ProjectConvenor instances will also be destroyed.
  has_many :projects, dependent: :destroy, inverse_of: :unit # projects first to remove tasks
  belongs_to :unit_definition, optional: true
  has_many :group_sets, dependent: :destroy, inverse_of: :unit # group sets next to remove groups
  has_many :task_definitions, dependent: :destroy, inverse_of: :unit
  has_many :tutorials, dependent: :destroy, inverse_of: :unit # tutorials need groups and tasks deleted before it...
  has_many :tutorial_streams, dependent: :destroy, inverse_of: :unit
  has_many :unit_roles, dependent: :destroy, inverse_of: :unit
  has_many :learning_outcomes, as: :context, dependent: :destroy # inverse_of: :unit
  has_many :marking_sessions, dependent: :destroy
  has_many :task_completion_snapshots, dependent: :destroy, inverse_of: :unit
  has_many :communication_sets, class_name: 'CommunicationSet', dependent: :destroy
  has_many :communication_rules, through: :communication_sets, class_name: 'CommunicationRule'
  has_many :communication_set_schedules, through: :communication_sets, class_name: 'CommunicationSetSchedule'
  has_many :unit_content_sites, dependent: :destroy
  has_many :unit_content_links, dependent: :destroy
  has_many :notifications, dependent: :destroy
  has_many :notification_unit_overrides, dependent: :destroy

  has_many :comments, through: :projects
  has_many :tasks, through: :projects
  has_many :groups, through: :group_sets
  has_many :tutorial_enrolments, through: :tutorials
  has_many :group_memberships, through: :groups
  has_many :teaching_staff, through: :unit_roles, class_name: 'User', source: 'user'
  has_many :task_engagements, through: :projects
  has_many :tii_submissions, through: :tasks
  has_many :tii_group_attachments, through: :task_definitions
  has_many :campuses, through: :tutorials

  has_one :d2l_assessment_mapping, dependent: :destroy

  # Unit has a teaching period
  belongs_to :teaching_period, optional: true

  belongs_to :main_convenor, class_name: 'UnitRole', optional: true

  belongs_to :draft_task_definition, class_name: 'TaskDefinition', optional: true

  belongs_to :overseer_image, optional: true

  validates :name, :description, presence: true
  validates :name, allowed_characters: { type: :unit_name }
  validates :code, allowed_characters: { type: :unit_code }

  validates :description, length: { maximum: 4095, allow_blank: true }

  validates :start_date, :end_date, :last_teaching_date, presence: true, unless: :learning_module?
  validates :teaching_period, :start_date, :end_date, :last_teaching_date, absence: true, if: :learning_module?
  validates :code, presence: true, uniqueness: { scope: :learning_module }, if: :learning_module?

  validates :code, uniqueness: { scope: :teaching_period, message: "%{value} already exists in this teaching period" }, if: :has_teaching_period?
  validates :extension_weeks_on_resubmit_request, :numericality => { :greater_than_or_equal_to => 0 }

  validates :feedback_warning_threshold_days,
            numericality: { greater_than_or_equal_to: 0 }

  validates :feedback_overflow_threshold_days,
            numericality: { greater_than_or_equal_to: 0 }

  validates :discuss_timeout_warning_days,
            numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :discuss_timeout_expire_days,
            numericality: { only_integer: true, greater_than_or_equal_to: 1 }

  validate :warning_not_greater_than_overflow
  validate :discuss_timeout_warning_before_expiry

  before_validation :default_last_teaching_date, on: :create
  before_validation :sync_last_teaching_date_with_end_date, on: :update
  before_validation :sync_details_from_unit_definition, if: :unit_definition

  validate :validate_end_date_after_start_date
  validate :validate_last_teaching_date
  validate :ensure_teaching_period_dates_match, if: :has_teaching_period?

  validate :ensure_main_convenor_is_appropriate, if: :main_convenor_id_changed?

  # Portfolio autogen date validations, must be after start date and before or equal to end date
  validate :autogen_date_within_unit_active_period, if: -> { start_date_changed? || end_date_changed? || teaching_period_id_changed? || portfolio_auto_generation_date_changed? }

  validate :cant_disable_aip_only_if_aip_tasks_exist
  validate :grade_definitions_are_valid
  validate :configured_grades_preserve_used_values, if: :will_save_change_to_grade_values?

  scope :current,               -> { current_for_date(Time.zone.now) }
  scope :current_for_date,      ->(date) { where('start_date <= ? AND end_date >= ?', date, date) }
  scope :not_current,           -> { not_current_for_date(Time.zone.now) }
  scope :not_current_for_date,  ->(date) { where('start_date > ? OR end_date < ?', date, date) }
  scope :set_active,            -> { where('active = ?', true) }
  scope :set_inactive,          -> { where('active = ?', false) }
  # Module progress stays live through marking, independently of task deadlines.
  scope :active_for_modules, lambda {
    left_joins(:teaching_period)
      .where(learning_module: false, active: true, archived: false)
      .where('units.teaching_period_id IS NULL OR teaching_periods.active_until > ?', Time.current)
  }
  # SQL equivalent of #within_teaching_dates?
  scope :within_teaching_dates, lambda { |now = Time.zone.now|
    set_active.where('units.end_date IS NULL OR units.end_date >= ?', now.to_date)
  }
  scope :within_last_teaching_date, lambda { |now = Time.zone.now|
    set_active.where('units.last_teaching_date >= ?', now.to_date)
  }

  include UnitTiiModule

  include UnitSimilarityModule

  validate :warning_not_greater_than_overflow

  def warning_not_greater_than_overflow
    return if feedback_warning_threshold_days <= feedback_overflow_threshold_days

    errors.add(
      :feedback_warning_threshold_days,
      'must be less than or equal to the overflow threshold'
    )
  end

  def discuss_timeout_warning_before_expiry
    return unless discuss_timeout_enabled
    return if discuss_timeout_warning_days < discuss_timeout_expire_days

    errors.add(:discuss_timeout_warning_days, 'must be less than the expiry days')
  end

  # Active and not past the end date (inclusive), which is kept in sync with the teaching period's.
  def within_teaching_dates?(now = Time.zone.now)
    !learning_module? && active? && (end_date.blank? || now.to_date <= end_date)
  end

  def within_last_teaching_date?(now = Time.zone.now)
    !learning_module? && active? && now.to_date <= last_teaching_date
  end

  def discuss_timeout_active?
    discuss_timeout_enabled && within_last_teaching_date?
  end

  def self.notify_discuss_timeouts!
    within_last_teaching_date.find_each(&:notify_discuss_timeouts!)
  end

  def notify_discuss_timeouts!
    return 0 unless discuss_timeout_active?

    discuss_timeout_tasks.find_each.sum do |task|
      notify_discuss_timeout_for(task)
    end
  end

  def discuss_timeout_tasks
    tasks
      .includes(:project, :task_definition)
      .where(task_status_id: TaskStatus.discuss.id)
      .where.not(moved_to_discuss_at: nil)
      .where('moved_to_discuss_at <= ?', discuss_timeout_warning_days.days.ago)
  end

  def notify_discuss_timeout_for(task, teaching_breaks: nil, now_time: Time.zone.now)
    return 0 if task.moved_to_discuss_at.blank?
    return 0 if now_time.to_date > last_teaching_date

    expiry_at = task.discuss_timeout_expiry_at(discuss_timeout_expire_days, teaching_breaks: teaching_breaks)
    return 0 if expiry_at.to_date >= last_teaching_date

    actor = task.project.tutor_for(task.task_definition) || main_convenor&.user
    return 0 if actor.blank?

    elapsed_days = task.discuss_timeout_elapsed_days(now_time, teaching_breaks: teaching_breaks)
    if now_time.in_time_zone(expiry_at.time_zone).to_date > expiry_at.to_date
      expire_discuss_timeout_task(task, actor)
    elsif elapsed_days >= discuss_timeout_warning_days
      warn_discuss_timeout_task(task, actor, teaching_breaks: teaching_breaks)
    else
      0
    end
  end

  def warn_discuss_timeout_task(task, actor, teaching_breaks: nil)
    return 0 if task.notified_discuss_warning_at.present?

    expiry_date = discuss_timeout_expiry_date(task, teaching_breaks: teaching_breaks)
    created_comment = false
    Task.transaction do
      comment = task.add_discuss_timeout_comment(
        actor,
        DiscussTimeoutComment.warning,
        "You must discuss this task with your tutor on or before #{formatted_discuss_timeout_date(expiry_date)}. If it has not been discussed by then, it will move to Fix and Resubmit, and you will need to resubmit your work."
      )
      raise ActiveRecord::Rollback if comment.blank?

      task.update!(notified_discuss_warning_at: Time.zone.now)
      queue_discuss_timeout_email(task, actor, :approaching, expiry_date)
      created_comment = true
    end

    created_comment ? 1 : 0
  end

  def expire_discuss_timeout_task(task, actor)
    return 0 if task.notified_discuss_expiry_at.present?

    created_comment = false
    Task.transaction do
      task.update!(notified_discuss_expiry_at: Time.zone.now)
      unless task.trigger_transition(trigger: 'fix', by_user: actor, system_transition: true)
        raise ActiveRecord::Rollback
      end

      comment = task.add_discuss_timeout_comment(
        actor,
        DiscussTimeoutComment.expired,
        "This task moved to Fix and Resubmit because it was not discussed by the deadline. Review any feedback and resubmit it when you are ready."
      )
      unless comment
        raise ActiveRecord::Rollback
      end

      queue_discuss_timeout_email(task, actor, :missed)
      created_comment = true
    end

    created_comment ? 1 : 0
  end

  def discuss_timeout_expiry_date(task, teaching_breaks: nil)
    task.discuss_timeout_expiry_date(discuss_timeout_expire_days, teaching_breaks: teaching_breaks)
  end

  def formatted_discuss_timeout_date(date)
    result = "the #{date.day.ordinalize} of #{Date::MONTHNAMES[date.month]}"
    return result if date.year == Time.zone.today.year

    "#{result} #{date.year}"
  end

  def queue_discuss_timeout_email(task, actor, type, expiry_date = nil)
    return unless task.project.enrolled

    kind = type == :approaching ? 'discuss_warning' : 'discuss_expired'
    return unless NotificationSetting.for(task.project.student).delivers?(self, kind, :email)

    SendDiscussTimeoutEmailJob.perform_async(task.id, actor.id, type.to_s, expiry_date&.iso8601)
  end

  def detailed_name
    return name if learning_module?

    "#{name} #{teaching_period.present? ? teaching_period.detailed_name : start_date.strftime('%Y-%m-%d')}"
  end

  def active_projects
    projects.where(enrolled: true)
  end

  def resume_module_progress
    return unless Unit.active_for_modules.exists?(id)

    ModuleTaskSync.resume_unit!(self)
  end

  def refresh_communication_schedule_caches
    communication_set_schedules.find_each(&:refresh_next_run_at!)
  end

  def saved_change_to_communication_schedule_inputs?
    saved_change_to_active? || saved_change_to_start_date? || saved_change_to_end_date?
  end

  def ordered_task_definitions
    task_definitions.order('start_date ASC, abbreviation ASC')
  end

  def convenors
    unit_roles.where(role_id: Role.convenor_id)
  end

  def staff
    unit_roles.where(role_id: [Role.convenor_id, Role.tutor_id])
  end

  def docker_image_name_tag
    return nil if overseer_image.nil?

    overseer_image.tag
  end

  def add_tutorial_stream(name, abbreviation, activity_type, category: nil)
    tutorial_stream = TutorialStream.new
    tutorial_stream.name = name
    tutorial_stream.abbreviation = abbreviation
    tutorial_stream.unit = self
    tutorial_stream.activity_type = activity_type
    tutorial_stream.category = category if category.present?
    tutorial_stream.save!

    # add after save to ensure valid tutorial stream
    self.tutorial_streams << tutorial_stream

    tutorial_stream
  end

  def update_tutorial_stream(existing_tutorial_stream, name, abbreviation, activity_type, category: nil)
    existing_tutorial_stream.name = name if name.present?
    existing_tutorial_stream.abbreviation = abbreviation if abbreviation.present?
    existing_tutorial_stream.activity_type = activity_type if activity_type.present?
    existing_tutorial_stream.category = category if category.present?
    existing_tutorial_stream.save!
    existing_tutorial_stream
  end

  def teaching_period_id=(tp_id)
    self.teaching_period = TeachingPeriod.find(tp_id)
    super(tp_id)
  end

  def teaching_period=(tp)
    if tp.present?
      self[:start_date] = tp.start_date
      self[:end_date] = tp.end_date
      self[:last_teaching_date] = tp.last_teaching_date
      self[:teaching_period_id] = tp.id
    end
    super(tp)
  end

  def has_teaching_period?
    self.teaching_period.present?
  end

  def has_main_content_site?
    unit_content_sites.exists?(is_main: true)
  end

  def grade_values
    grade_definitions.filter_map { |definition| definition['value'] unless definition['value'] == -1 }
  end

  def grade_definitions
    normalize_grade_definitions(self[:grade_values])
  end

  def grade_value?(value)
    grade_values.include?(value.to_i)
  end

  def assessment_grade_value?(value)
    grade_definitions.any? { |definition| definition['value'] == value.to_i }
  end

  def grade_definition(value)
    return nil if value.nil?

    grade_definitions.find { |definition| definition['value'] == value.to_i }
  end

  def grade_label(value)
    grade_definition(value)&.fetch('label', nil) || GradeHelper.grade_for(value)
  end

  def grade_abbreviation(value)
    grade_definition(value)&.fetch('abbreviation', nil) || GradeHelper.short_grade_for(value)
  end

  def grade_definitions=(definitions)
    normalized = normalize_grade_definitions(definitions, sort: false)
    fail_definition = normalized.find { |definition| definition['value'] == -1 }
    target_definitions = normalized.reject { |definition| definition['value'] == -1 }

    fail_definition['value'] = -1
    target_definitions.each_with_index { |definition, index| definition['value'] = index }
    self[:grade_values] = grade_values_for_column([fail_definition, *target_definitions])
  end

  def grade_values_for_column(definitions)
    if self.class.type_for_attribute('grade_values').is_a?(ActiveRecord::Type::Json)
      definitions
    else
      definitions.to_json
    end
  end

  def ensure_teaching_period_dates_match
    if self[:start_date] != teaching_period.start_date
      errors.add(:start_date, "should match teaching period date")
    end
    if self[:end_date] != teaching_period.end_date
      errors.add(:end_date, "should match teaching period date")
    end
    if last_teaching_date != teaching_period.last_teaching_date
      errors.add(:last_teaching_date, "should match teaching period date")
    end
  end

  def ensure_main_convenor_is_appropriate
    return if main_convenor_id.nil?

    errors.add(:main_convenor, "must be a staff member from unit") unless id == main_convenor.unit_id
    errors.add(:main_convenor, "must be configured to administer unit") unless main_convenor.is_convenor?
    errors.add(:main_convenor, "cannot be observer only") if main_convenor.observer_only?
    errors.add(:main_convenor, "must be capable of administering units - ensure user has appropriate permissions (contact admin staff to update)") unless main_convenor_user.has_convenor_capability?
  end

  def cant_disable_aip_only_if_aip_tasks_exist
    return unless will_save_change_to_mark_late_submissions_as_assess_in_portfolio?
    return if mark_late_submissions_as_assess_in_portfolio? # only care about disabling

    if tasks.where(task_status_id: TaskStatus.assess_in_portfolio.id).exists?
      errors.add(:mark_late_submissions_as_assess_in_portfolio, "cannot be disabled while tasks are in the Assess in Portfolio state")
    end
  end

  def grade_definitions_are_valid
    definitions = grade_definitions
    values = definitions.map { |definition| definition['value'] }
    target_values = values.reject { |value| value == -1 }

    errors.add(:grade_definitions, 'must include a failure grade and at least one target grade') if definitions.length < 2
    errors.add(:grade_definitions, 'must include index -1 exactly once') unless values.count(-1) == 1
    errors.add(:grade_definitions, 'target grade indexes must be unique non-negative integers') unless target_values.all? { |value| value >= 0 } && target_values.uniq.length == target_values.length
    errors.add(:grade_definitions, 'must use unique identifiers') unless definitions.map { |definition| definition['id'] }.uniq.length == definitions.length
    errors.add(:grade_definitions, 'must use unique labels') unless definitions.map { |definition| definition['label'].downcase }.uniq.length == definitions.length
    errors.add(:grade_definitions, 'must use unique abbreviations') unless definitions.map { |definition| definition['abbreviation'].downcase }.uniq.length == definitions.length

    definitions.each do |definition|
      errors.add(:grade_definitions, 'labels must be present and no longer than 50 characters') unless definition['label'].present? && definition['label'].length <= 50
      errors.add(:grade_definitions, 'abbreviations must be present and no longer than 10 characters') unless definition['abbreviation'].present? && definition['abbreviation'].length <= 10
    end
  end

  def configured_grades_preserve_used_values
    used_values = task_definitions.distinct.pluck(:target_grade)
    used_values |= projects.distinct.pluck(:target_grade, :submitted_grade).flatten.compact
    used_values |= tasks.distinct.pluck(:grade).compact
    used_values |= communication_rules.joins(:communication_conditions)
                                      .pluck('communication_conditions.target_grade', 'communication_conditions.task_target_grade')
                                      .flatten
                                      .compact
    used_values |= communication_rules.joins(:communication_actions)
                                      .pluck('communication_actions.target_grade')
                                      .compact
    previous_definitions = normalize_grade_definitions(attribute_in_database('grade_values'))
    current_by_id = grade_definitions.index_by { |definition| definition['id'] }

    changed_values = used_values.select do |value|
      previous_definition = previous_definitions.find { |definition| definition['value'] == value }
      current_definition = current_by_id[previous_definition&.fetch('id', nil)]
      current_definition.nil? || current_definition['value'] != value
    end

    errors.add(:grade_definitions, "cannot remove or reorder grades currently in use at indexes: #{changed_values.uniq.sort.join(', ')}") if changed_values.any?
  end

  def normalize_grade_definitions(raw_definitions, sort: true)
    raw_definitions = DEFAULT_GRADE_DEFINITIONS if raw_definitions.blank?
    raw_definitions = JSON.parse(raw_definitions) if raw_definitions.is_a?(String)

    definitions = Array(raw_definitions).map do |definition|
      definition = definition.to_h if definition.respond_to?(:to_h)
      if definition.is_a?(Hash)
        definition = definition.stringify_keys
        {
          'id' => definition['id'].presence || SecureRandom.uuid,
          'value' => definition['value'].to_i,
          'label' => definition['label'].to_s.strip,
          'abbreviation' => definition['abbreviation'].to_s.strip.upcase
        }
      else
        value = definition.to_i
        default = DEFAULT_GRADE_DEFINITIONS.find { |item| item['value'] == value }
        default&.dup || {
          'id' => "grade-#{value}",
          'value' => value,
          'label' => "Grade #{value}",
          'abbreviation' => "G#{value}"
        }
      end
    end

    unless definitions.any? { |definition| definition['value'] == -1 }
      definitions.unshift(DEFAULT_GRADE_DEFINITIONS.first.dup)
    end

    sort ? definitions.sort_by { |definition| definition['value'] } : definitions
  end

  def validate_end_date_after_start_date
    if end_date.present? && start_date.present? && end_date < start_date
      errors.add(:end_date, "should be after the Start date")
    end
  end

  def default_last_teaching_date
    self.last_teaching_date ||= teaching_period&.last_teaching_date || end_date&.to_date
  end

  def sync_details_from_unit_definition
    self.code = unit_definition.code
    self.name = unit_definition.name
    self.description = unit_definition.description.presence || unit_definition.name
  end

  def sync_last_teaching_date_with_end_date
    return unless will_save_change_to_end_date? && !will_save_change_to_last_teaching_date?
    return unless last_teaching_date == end_date_change_to_be_saved.first&.to_date

    self.last_teaching_date = end_date&.to_date
  end

  def validate_last_teaching_date
    return if start_date.blank? || end_date.blank? || last_teaching_date.blank?
    return if last_teaching_date.between?(start_date.to_date, end_date.to_date)

    errors.add(:last_teaching_date, 'must be between the start and end dates')
  end

  def autogen_date_within_unit_active_period
    if [start_date, end_date, portfolio_auto_generation_date].all?(&:present?) && !(start_date < portfolio_auto_generation_date && portfolio_auto_generation_date <= end_date)
      errors.add(:portfolio_auto_generation_date, "should be after unit start date and before unit end date")
    end
  end

  def rollover(teaching_period, start_date, end_date, new_code, last_teaching_date = nil, next_program: nil)
    raise ArgumentError, 'Learning modules do not roll over' if learning_module?

    new_unit = self.dup
    new_unit.program_id = nil

    if new_code.present? && new_code != code
      new_unit.code = new_code
      new_unit.unit_definition = nil
    end

    if teaching_period.present?
      new_unit.teaching_period = teaching_period
    else
      new_unit.teaching_period = nil
      new_unit.start_date = start_date
      new_unit.end_date = end_date
      new_unit.last_teaching_date = last_teaching_date || end_date&.to_date
    end

    # Clear archived
    new_unit.archived = false

    if self.portfolio_auto_generation_date.present?
      # Update the portfolio auto generation date to be the same day of the week and week number as the old date
      new_unit.portfolio_auto_generation_date = new_unit.date_for_week_and_day(week_number(self.portfolio_auto_generation_date), Date::ABBR_DAYNAMES[self.portfolio_auto_generation_date.wday])
    end

    # Clear main convenor - do not use old role id
    new_unit.main_convenor_id = nil

    new_unit.save!

    # Only employ the main convenor... they can add additional staff
    new_unit.employ_staff main_convenor_user, Role.convenor

    rollover = ProgramRollover.new(self, new_unit)
    if program_id?
      next_program ||= ProgramRollover.destination!(self, teaching_period&.id, start_date)
      ProgramLink.new(next_program, new_unit).link!
    end

    # Duplicate tutorial streams
    tutorial_streams.each do |tutorial_stream|
      new_unit.tutorial_streams << tutorial_stream.dup unless tutorial_stream.inherited_from_program?
    end

    # Duplicate group sets - before tasks as some tasks are group tasks
    group_sets.each do |group_set|
      new_unit.group_sets << group_set.dup unless group_set.inherited_from_program?
    end

    # Old outcome to new outcome mapping
    outcome_mapping = {}

    # Duplicate unit learning outcomes - before task definitions as they are linked to them
    learning_outcomes.each do |learning_outcome|
      new_outcome = learning_outcome.dup
      new_outcome.context = new_unit
      new_outcome.save!
      new_unit.learning_outcomes << new_outcome
      outcome_mapping[learning_outcome] = new_outcome
    end

    # Remap prerequisites to the new teaching definitions, including module placements.
    task_mapping = {}
    task_definitions.each do |td|
      new_td = td.inherited_from_program? ? rollover.inherited_task!(td) : td.copy_to(new_unit)
      task_mapping[td.id] = new_td

      td.learning_outcomes.each do |learning_outcome| # for each old task definition, duplicate the learning outcomes associated with it aswell
        new_outcome = learning_outcome.dup
        new_td.learning_outcomes << new_outcome
        outcome_mapping[learning_outcome] = new_outcome
      end

      # Update default task definition if necessary
      if self.draft_task_definition == td
        new_unit.update(draft_task_definition: new_td)
      end
    end

    task_definitions.each do |td|
      new_td = task_mapping.fetch(td.id)
      # Duplicate task prerequisites
      td.task_prerequisites.each do |prereq|
        new_prerequisite = task_mapping.fetch(prereq.prerequisite_id)
        # Older units could require a module task for a regular teaching task.
        next if new_prerequisite.module_task_definition_id? && !new_td.module_task_definition_id?

        TaskPrerequisite.create!(
          task_definition: new_td,
          prerequisite: new_prerequisite,
          task_status_id: prereq.task_status_id
        )
      end

      # Program prompts have already synced. Module placements read from their source.
      next if td.module_task_definition_id? || td.inherited_from_program?

      td.discussion_prompts.each do |prompt|
        DiscussionPrompt.create!({
          task_definition: new_td,
          content: prompt.content,
          priority: prompt.priority
        })
      end
    end

    # Link outcomes
    outcome_mapping.each do |old_outcome, new_outcome|
      old_outcome.linked_outcomes.each do |old_linked_outcome|
        new_target = outcome_mapping[old_linked_outcome] || old_linked_outcome

        if new_outcome.present? && new_target.present?
          LearningOutcomeLink.create!(source_id: new_outcome.id, target_id: new_target.id)
        end
      end
    end

    communication_sets.each do |communication_set|
      communication_set.copy_to(new_unit)
    end

    copy_content_to(new_unit)

    # Now duplicate all feedback chips
    chip_mapping = {}

    outcome_mapping.each do |source_outcome, new_outcome|
      source_outcome.feedback_chips.find_each do |chip|
        new_chip = chip.dup
        new_chip.learning_outcome = new_outcome
        new_chip.parent_chip = nil
        new_chip.save!
        chip_mapping[chip.id] = new_chip
      end

      source_outcome.feedback_chips.where.not(parent_chip_id: nil).find_each do |old_chip|
        child_chip = chip_mapping.fetch(old_chip.id)
        parent_chip = chip_mapping.fetch(old_chip.parent_chip_id)
        child_chip.update!(parent_chip: parent_chip)
      end
    end

    rollover.copy_groups! if program_definition_id?
    new_unit
  end

  # Shared sites already exist in the new child. Reuse them for local links.
  def copy_content_to(new_unit)
    site_mapping = {}
    unit_content_sites.each do |site|
      if site.inherited_from_program?
        site_mapping[site.id] = new_unit.unit_content_sites.find_by(name: site.name)
      elsif File.exist?(site.archive_path.to_s)
        site_mapping[site.id] = site.copy_to(new_unit)
      end
    end
    unit_content_links.each do |link|
      next if link.inherited_from_program?
      next unless site_mapping[link.unit_content_site_id]

      new_link = link.dup
      new_link.unit = new_unit
      new_link.unit_content_site = site_mapping.fetch(link.unit_content_site_id)
      new_link.save!
    end
  end
  private :copy_content_to

  def student_tasks
    tasks.joins(:task_definition).where('projects.enrolled = TRUE')
  end

  def self.for_user_admin(user)
    if user.has_admin_capability?
      Unit.all
    elsif user.observe_all_units?
      Unit.where(learning_module: false).or(Unit.where(id: user.unit_roles.select(:unit_id)))
    elsif user.has_auditor_capability?
      # Limit range of units that the auditor has access to
      earliest_unit_start_date = Time.zone.today - Doubtfire::Application.config.auditor_unit_access_years
      Unit.all.where('start_date >= :earliest_unit_start_date AND end_date < :today', earliest_unit_start_date: earliest_unit_start_date, today: DateTime.now)
    else
      Unit.joins(:unit_roles).where('unit_roles.user_id = :user_id AND unit_roles.role_id = :convenor_role', user_id: user.id, convenor_role: Role.convenor.id)
    end
  end

  def self.default
    unit = new

    unit.name         = 'New Unit'
    unit.description  = 'Enter a description for this unit.'
    unit.start_date   = Time.zone.today
    unit.end_date     = 13.weeks.from_now

    unit
  end

  #
  # Returns the tutors associated with this Unit
  # - includes convenor
  def tutors
    User.teaching(self)
  end

  delegate :user, to: :main_convenor, prefix: true

  def students
    learning_module? ? projects.none : projects
  end

  def student_query(enrolled)
    # Aggregate per project so the main query does not join every task, similarity and note
    project_similarities = Task.joins(:project)
                               .where(projects: { unit_id: id })
                               .joins('INNER JOIN task_similarities ON task_similarities.task_id = tasks.id')
                               .group('tasks.project_id')
                               .select('tasks.project_id', 'MAX(CASE WHEN task_similarities.flagged THEN task_similarities.pct ELSE 0 END) AS max_pct')
    project_staff_notes = StaffNote.joins(:project)
                                   .where(projects: { unit_id: id })
                                   .group(:project_id)
                                   .select(:project_id, 'COUNT(*) AS note_count')

    q = students
        .joins(:user)
        .joins("LEFT OUTER JOIN (#{project_similarities.to_sql}) project_similarities ON project_similarities.project_id = projects.id")
        .joins('LEFT OUTER JOIN tutorial_enrolments ON tutorial_enrolments.project_id = projects.id')
        .joins('LEFT OUTER JOIN tutorials ON tutorials.id = tutorial_enrolments.tutorial_id')
        .joins('LEFT OUTER JOIN tutorial_streams ON tutorials.tutorial_stream_id = tutorial_streams.id')
        .joins("LEFT OUTER JOIN (#{project_staff_notes.to_sql}) project_staff_notes ON project_staff_notes.project_id = projects.id")
        .group(
          'projects.id',
          'projects.target_grade',
          'projects.task_stats',
          'projects.submitted_grade',
          'projects.enrolled',
          'projects.campus_id',
          'users.first_name',
          'users.last_name',
          'users.username',
          'users.id',
          'users.email',
          'projects.portfolio_production_date',
          'projects.compile_portfolio',
          'projects.grade',
          'projects.grade_rationale',
          'projects.spec_con_days',
        )
        .select(
          'projects.id AS project_id',
          'projects.enrolled AS enrolled',
          'projects.task_stats AS task_stats',
          'projects.campus_id AS campus_id',
          'projects.spec_con_days AS spec_con_days',
          'users.first_name AS first_name',
          'users.last_name AS last_name',
          'users.nickname AS nickname',
          'users.student_id AS student_id',
          'users.username AS username',
          'users.id AS user_id',
          'users.email AS student_email',
          'projects.target_grade AS target_grade',
          'projects.submitted_grade AS submitted_grade',
          'projects.compile_portfolio AS compile_portfolio',
          'projects.grade AS grade',
          'projects.grade_rationale AS grade_rationale',
          'projects.spec_con_days AS spec_con_days',
          'projects.portfolio_production_date AS portfolio_production_date',
          'COALESCE(MAX(project_similarities.max_pct), 0) AS task_similarities_max_pct',
          # Get tutorial for each stream in unit
          *tutorial_streams.map { |s| "MAX(CASE WHEN tutorials.tutorial_stream_id = #{s.id} OR tutorials.tutorial_stream_id IS NULL THEN tutorials.id ELSE NULL END) AS tutorial_#{s.id}" },
          # Get tutorial for case when no stream
          "MAX(CASE WHEN tutorial_streams.id IS NULL THEN tutorials.id ELSE NULL END) AS tutorial",
          'COALESCE(MAX(project_staff_notes.note_count), 0) AS staff_note_count',
          'projects.portfolio_submission_date as portfolio_submission_date'
        )
        .order('users.first_name')

    if enrolled
      q = q.where('projects.enrolled = TRUE')
    else
      q = q.where('projects.enrolled = FALSE')
    end

    map_stats = lambda { |t| begin t.task_stats.present? ? JSON.parse(t.task_stats) : {} rescue {} end }

    q.map do |t|
      result = {
        id: t.project_id,
        enrolled: t.enrolled,
        campus_id: t.campus_id,
        student: {
          id: t.user_id,
          student_id: t.student_id,
          username: t.username,
          email: t.student_email,
          first_name: t.first_name,
          last_name: t.last_name,
          nickname: t.nickname
        },
        target_grade: t.target_grade,
        submitted_grade: t.submitted_grade,
        compile_portfolio: t.compile_portfolio,
        grade: t.grade,
        grade_rationale: t.grade_rationale,
        similarity_flag: t.task_similarities_max_pct > 0,
        has_portfolio: !t.portfolio_production_date.nil?,
        stats: map_stats.call(t),
        staff_note_count: t.staff_note_count,
        portfolio_submission_date: t.portfolio_submission_date,
        spec_con_days: t.spec_con_days,
        tutorial_enrolments: tutorial_streams.map do |s|
          {
            stream_abbr: s.abbreviation,
            tutorial_id: t["tutorial_#{s.id}"]
          }
        end
      }

      if tutorial_streams.empty?
        result[:tutorial_enrolments] = [{ tutorial_id: t['tutorial'] }]
      end
      result
    end
  end

  #
  # Returns the email of the first convenor or the first administrator if there
  # are no convenors
  #
  def convenor_email
    convenor = convenors.first
    if convenor
      convenor.user.email
    else
      User.admins.first.email
    end
  end

  # Adds a staff member for a role in a unit
  def employ_staff(user, role)
    old_role = unit_roles.where('user_id=:user_id', user_id: user.id).first
    return old_role unless old_role.nil?

    if (role != Role.student) && user.has_tutor_capability?
      new_staff = UnitRole.new
      new_staff.user_id = user.id
      new_staff.unit_id = id
      new_staff.role_id = role.id
      new_staff.save!

      if main_convenor.nil?
        update!(main_convenor_id: new_staff.id)
      end

      new_staff
    end
  end

  def lms_manager?(user)
    user.has_admin_capability? || main_convenor&.user_id == user.id
  end

  def unit_role_for(user)
    unit_roles.find_by(user: user)
  end

  # Adds a user to this project.
  def enrol_student(user, campus)
    # Validates that a student is not already assigned to the unit
    existing_project = projects.where('user_id=:user_id', user_id: user.id).first
    if existing_project
      if existing_project.enrolled == false
        existing_project.enrolled = true
        existing_project.campus = campus
        existing_project.save!
      end

      return existing_project
    end

    Project.create!(
      user_id: user.id,
      unit_id: id,
      task_stats: Project::DEFAULT_TASK_STATS,
      campus: campus
    )
  end

  def tutorial_with_abbr(abbr)
    tutorials.where(abbreviation: abbr).first
  end

  # Use institution settings to sync student enrolments
  def sync_enrolments
    result = Doubtfire::Application.config.institution_settings.sync_enrolments(self)

    return if result.nil?

    logger.info "#{code} - Import success for #{result[:success].count} students" unless result[:success].count == 0
    logger.info "#{code} - Skipped #{result[:ignored].count} students" unless result[:ignored].count == 0
    logger.info "#{code} - Errors #{result[:errors].count} students" unless result[:errors].count == 0

    result[:errors].each do |err|
      logger.error "#{err[:message]} --> #{err[:row]}"
    end
    logger.info "---" unless result[:errors].count == 0

    result
  end

  def import_grades_from_csv(file, assessor_id, progress_callback: nil)
    success = []
    errors = []
    ignored = []

    assessor = User.find(assessor_id)

    csv = CSV.new(File.read(file), headers: true,
                                   header_converters: [->(i) { i.nil? ? '' : i }, :downcase, ->(hdr) { hdr.strip unless hdr.nil? }],
                                   converters: [->(i) { i.nil? ? '' : i }, ->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }])
    # Read the header row to determine what kind of file it is
    if csv.header_row?
      csv.shift
    else
      errors << { row: [], message: "Header row missing" }
      return
    end

    total_rows = csv.read.size
    progress_callback.call(message: "Parsing CSV", rows_processed: 0, total_rows: total_rows) if progress_callback


    row_count = 0
    # Loop over csv rows converting to hash values
    CSV.foreach(file, headers: true,
                      header_converters: [->(i) { i.nil? ? '' : i }, :downcase, ->(hdr) { hdr.strip unless hdr.nil? }],
                      converters: [->(i) { i.nil? ? '' : i }, ->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }]) do |row|
      begin
        row_count += 1
        progress_callback.call(message: "Importing grades", rows_processed: row_count, total_rows: total_rows) if progress_callback

        missing = missing_headers(row, %w(unit_code username student_id rationale))
        if missing.count > 0
          errors << { row: row, message: "Missing headers: #{missing.join(', ')}" }
          next
        end

        if self.code != row['unit_code']
          ignored << { row: row, message: "Unit code is different" }
          next
        end

        student = User.find_by(username: row['username'])

        if student.nil?
          errors << { row: row, message: "Could not find student" }
          next
        end

        project = self.projects.find_by(user: student)

        if project.nil?
          errors << { row: row, message: "Student is not enrolled in unit" }
          next
        end

        if project.grade == row['grade'].to_i && project.grade_rationale.to_s.strip == row['rationale'].to_s.strip
          ignored << { row: row, message: "No change" }
          next
        end



        project.update!(
          grade: row['grade'],
          grade_rationale: row['rationale'],
          assessor: assessor
        )

        success << { row: row, message: "Grade updated: #{row['grade']}" }
      rescue Exception => e
          errors << { row: row, message: e.message }
      end
    end # for each csv row

    {
      success: success,
      ignored: ignored,
      errors: errors
    }
  end
  #
  # Imports users into a project from CSV file.
  # Format: Unit Code, Student ID,First Name, Surname, email, tutorial, campus
  # Expected columns: unit_code, username, first_name, last_name, email, tutorial, campus
  #
  def import_users_from_csv(file, progress_callback: nil)
    success = []
    errors = []
    ignored = []

    result = {
      success: success,
      ignored: ignored,
      errors: errors
    }

    csv = CSV.new(File.read(file), headers: true,
                                   header_converters: [->(i) { i.nil? ? '' : i }, :downcase, ->(hdr) { hdr.strip unless hdr.nil? }],
                                   converters: [->(i) { i.nil? ? '' : i }, ->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }])
    # Read the header row to determine what kind of file it is
    if csv.header_row?
      csv.shift
    else
      errors << { row: [], message: "Header row missing" }
      return
    end

    progress_callback.call(message: "Parsing CSV", rows_processed: 0) if progress_callback

    # Check if these headers should be processed by institution file or from DF format
    # Asking "Who will convert the users to the right format?"
    # If these are "institution formatted"? then use import settings from institution settings
    # Which contain:
    #  - function to check if row is missing header values
    #  - function to convert row to hash in the required format
    #  - booleans for replacing tutorial/campus if different
    if Doubtfire::Application.config.institution_settings.are_headers_institution_users? csv.headers
      logger.debug 'Importing users using institution\'s import settings'
      import_settings = Doubtfire::Application.config.institution_settings.user_import_settings_for(csv.headers)
    else
      logger.debug 'Importing users using default import settings'
      if tutorial_streams.count > 0
        stream_names = tutorial_stream_abbr.map { |abbr| abbr.downcase }
      else
        stream_names = ['tutorial']
      end

      # Settings include:
      #   missing_headers_lambda - lambda to check if row is missing key data, so that students missing
      #                            any of these header names does not get imported and the missing header
      #                            is reported.
      #   fetch_row_data_lambda - lambda to convert row from csv to required import data. Called for each
      #                           row that has the required headers.
      #   replace_existing_tutorial - boolean to indicate if tutorials in csv override ones in doubtfire
      #   replace_existing_campus - boolean to indicate if campus in csv override ones in doubtfire
      import_settings = {
        missing_headers_lambda: ->(row) {
          missing_headers(row, %w(unit_code username student_id first_name last_name email campus) + stream_names)
        },
        fetch_row_data_lambda: ->(row, unit) {
          tutorials = []

          stream_names.each do |stream|
            tutorials << row[stream] if row[stream].present?
          end

          {
            unit_code: row['unit_code'],
            username: row['username'],
            student_id: row['student_id'],
            first_name: row['first_name'],
            nickname: nil,
            last_name: row['last_name'],
            email: row['email'],
            enrolled: true,
            tutorials: tutorials,
            campus: row['campus']
          }
        },
        replace_existing_tutorial: true,
        replace_existing_campus: true,
        merge_duplicate_students: false, # If true, will merge duplicate students into one entry, combining their tutorials
      }
    end

    student_list = []

    row_count = 0
    # Loop over csv rows converting to hash values
    CSV.foreach(file, headers: true,
                      header_converters: [->(i) { i.nil? ? '' : i }, :downcase, ->(hdr) { hdr.strip unless hdr.nil? }],
                      converters: [->(i) { i.nil? ? '' : i }, ->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }]) do |row|
      # Check data has headers
      missing = import_settings[:missing_headers_lambda].call(row)
      if missing.count > 0
        errors << { row: row, message: "Missing headers: #{missing.join(', ')}" }
        next
      end
      row_count += 1
      begin
        # Convert to hash...
        progress_callback.call(message: "Parsing CSV", total_rows: row_count) if progress_callback
        row_data = import_settings[:fetch_row_data_lambda].call(row, self)
        row_data[:row] = row
        # Store in list...
        student_list << row_data
      rescue Exception => e
        errors << { row: row, message: e.message }
      end
    end # for each csv row

    # Now process the listt
    sync_enrolment_with(student_list, import_settings, result, progress_callback: progress_callback)
  end

  # Sync the unit enrolment details eith the list of enrolment data. The enrolment data
  # is a list to hashes. Each hash contains the following:
  #     -:row the string data associated with the change
  #     -:username the student username
  #     -:student_id
  #     -:first_name
  #     -:last_name
  #     -:nickname
  #     -:email
  #     -:tutorial_codes
  #     -:enrolled (boolean)
  #     -:campus
  # This will ensure that there is only one listing per student in the data that
  # is then used to update the student enrolments.
  #
  # Settings include:
  #   missing_headers_lambda - lambda to check if row is missing key data
  #   fetch_row_data_lambda - lambda to convert row from csv to required import data
  #   replace_existing_tutorial - boolean to indicate if tutorials in csv override ones in doubtfire
  #   replace_existing_campus - boolean to indicate if campus in csv override ones in doubtfire
  def sync_enrolment_with(enrolment_data, import_settings, result, progress_callback: nil)
    progress_callback.call(message: "Validating CSV", rows_processed: 0) if progress_callback

    # Get lists for reporting results
    errors = result[:errors]
    ignored = result[:ignored]

    # Record changes ready to process - map on username to ensure only one option per user
    # enrol will override withdraw
    changes = {}

    # For each row
    enrolment_data.each do |row_data|
      begin
        if row_data[:username].nil?
          ignored << { row: row_data[:row], message: "Skipping row with missing username" }
          next
        end

        unit_code = row_data[:unit_code]

        # Check it is one of the unit codes
        unless code == unit_code || code.split('/').include?(unit_code)
          ignored << { row: row_data[:row], message: "Invalid unit code. #{unit_code} does not match #{code}" }
          next
        end

        # now record changes...
        username = row_data[:username].downcase

        # do we already have this user?
        if changes.key? username
          if row_data[:enrolled] # they should be enrolled - record that... overriding anything else
            # record previous row as ignored
            ignored_entry = { row: changes[username][:row], message: 'Skipping duplicate role - ensuring enrolled.' }

            # Allocate+ csv data may have duplicate student rows for each tutorial enrolment
            if import_settings[:merge_duplicate_students]
                # Init the tutorials array if nil
                row_data[:tutorials] ||= []
                changes[username][:tutorials] ||= []

                # Combine the tutorials from both rows so that the student is enrolled into each tutorial
                row_data[:tutorials].concat(changes[username][:tutorials])

                # Prefer values from previous row, but fallback to current row data if nil
                row_data[:unit_code] = changes[username][:unit_code] || row_data[:unit_code]
                row_data[:username] = changes[username][:username] || row_data[:username]
                row_data[:student] = changes[username][:student] || row_data[:student]
                row_data[:first] = changes[username][:first] || row_data[:first]
                row_data[:last] = changes[username][:last] || row_data[:last]
                row_data[:nickname] = changes[username][:nickname] || row_data[:nickname]
                row_data[:email] = changes[username][:email] || row_data[:email]
                row_data[:enrolled] = changes[username][:enrolled] || row_data[:enrolled]
                row_data[:campus] = changes[username][:campus] || row_data[:campus]
                ignored_entry[:message] += ' Merged duplicate student data.'
            end

            ignored << ignored_entry
            changes[username] = row_data
          else
            # record this row as skipped
            ignored << { row: row_data[:row], message: "Skipping duplicate role" }
          end
        else # dont have the user so record them - will add to result when processed
          changes[username] = row_data
        end
      rescue Exception => e
        errors << { row: row_data[:row], message: e.message }
      end
    end # for each csv row

    update_student_enrolments(changes, import_settings, result, progress_callback: progress_callback)
  end # csv import

  # Apply enrolment changes. The changes parameter should be:
  # - A hash
  # - Key = student username
  # - Value = hash of
  #     -:row the string data associated with the change
  #     -:username the student username (also the key to this data)
  #     -:student_id
  #     -:first_name
  #     -:last_name
  #     -:nickname
  #     -:email
  #     -:tutorials array of [tutorial_code, ...]
  #     -:enrolled
  #     -:campus
  # Import settings is:
  # - A hash
  # - :replace_existing_tutorial boolean
  # - :replace_existing_campus boolean
  #
  # Returns hash with :success, :ignored, :errors
  def update_student_enrolments(changes, import_settings, result, progress_callback: nil)
    tutorial_cache = {}
    # Get lists for reporting results
    success = result[:success]
    errors = result[:errors]
    ignored = result[:ignored]

    # now apply the changes...
    changes.each_value.with_index(1) do |row_data, row_count|
      progress_callback&.call(message: "Importing students", total_rows: changes.count, rows_processed: row_count)
      begin
        row = row_data[:row]
        username = row_data[:username].downcase
        unit_code = row_data[:unit_code]
        student_id = row_data[:student_id]
        first_name = row_data[:first_name].nil? ? nil : row_data[:first_name].titleize
        last_name = row_data[:last_name].nil? ? nil : row_data[:last_name].titleize
        nickname = row_data[:nickname].nil? ? nil : row_data[:nickname].titleize
        email = row_data[:email]
        tutorials = row_data[:tutorials]
        campus_data = row_data[:campus]

        # If either first or last name is nil... copy over the other component
        first_name = first_name || last_name
        last_name = last_name || first_name
        nickname = nickname || first_name

        if email !~ /\A([^@\s]+)@((?:[-a-z0-9]+\.)+[a-z]{2,})\z/i
          errors << { row: row, message: "Invalid email address (#{email})" }
          next
        end

        # Perform withdraw if needed...
        unless row_data[:enrolled]
          withdraw_user(username, success, ignored)
          # Move to next row as this was a withdraw...
          next
        end

        # Find the campus
        campus = campus_data.present? ? Campus.find_by('abbreviation = :name OR name = :name', name: campus_data) : nil
        if campus_data.present? && campus.nil?
          errors << { row: row, message: "Unable to find campus (#{campus_data})" }
          next
        end

        # It is an enrolment... so first find the user
        project_participant = User.find_or_create_by(username: username) do |new_user|
          new_user.first_name         = first_name
          new_user.last_name          = last_name
          new_user.student_id         = student_id
          new_user.nickname           = nickname
          new_user.role_id            = Role.student_id
          new_user.email              = email
          new_user.encrypted_password = BCrypt::Password.create('password')
        end

        # If new user then make sure they are saved
        unless project_participant.persisted?
          project_participant.save
        end

        #
        # Only import if a valid user - or if save worked
        #
        if project_participant.persisted?
          # Add in the student id if it was supplied...
          if (project_participant.student_id.blank? || project_participant.student_id != student_id) && student_id.present?
            project_participant.student_id = student_id
            project_participant.save!
          end

          # Clear success message...
          success_message = String.new('')
          ignored_message = String.new('No change.')

          # Now find the project for the user
          user_project = projects.where(user_id: project_participant.id).first

          # Add the user to the project (if not already in there)
          if user_project.nil?
            # Enrol user...
            user_project = enrol_student(project_participant, campus)
            success_message << 'Enrolled student.'
            new_project = true
          else
            new_project = false # We are updating existing project
            # update enrolment... if currently not enrolled
            unless user_project.enrolled
              user_project.enrolled = true
              user_project.save
              success_message << 'Re-enrolled student.'
            end

            # update campus if available, and either not provided and available or should be replaced
            if campus.present? && (user_project.campus_id.nil? || (import_settings[:replace_existing_campus] && user_project.campus_id != campus.id))
              user_project.campus_id = campus.id
              user_project.save
              success_message << 'Campus updated.'
            end
          end

          # Only update if we will change tutorial enrolments... or no enrolment
          if import_settings[:replace_existing_tutorial] || new_project || user_project.tutorial_enrolments.count == 0

            # Now loop through the tutorials and enrol the student...
            tutorials.each do |tutorial_code|
              # find the tutorial for the user
              tutorial = tutorial_cache[tutorial_code] || tutorial_with_abbr(tutorial_code)
              tutorial_cache[tutorial_code] ||= tutorial

              next if tutorial.blank?

              # Use tutorial as we have it :)
              begin
                unless user_project.enrolled_in?(tutorial)
                  user_project.enrol_in tutorial
                  success_message << ' Enrolled in ' << tutorial.abbreviation
                  next
                end
                ignored_message << ' No change to ' << tutorial.abbreviation
              rescue Exception => e
                errors << { row: row, message: "#{success_message} UNABLE TO enroll in #{tutorial.abbreviation} #{e.message}" }
              end
            end
          end

          if success_message.empty?
            ignored << { row: row, message: ignored_message }
          else
            success << { row: row, message: success_message }
          end
        else
          errors << { row: row, message: "Student record is invalid. #{project_participant.errors.full_messages.first}" }
        end
      rescue Exception => e
        errors << { row: row, message: e.message }
      end
    end

    result
  end

  def withdraw_user(username, result)
    success = result[:success]
    ignored = result[:ignored]

    # Find the user
    project_participant = User.where(username: username)

    # If they dont exist... ignore
    if project_participant.nil? || project_participant.count == 0
      ignored << { row: row, message: "Ignoring student to withdraw, as not enrolled" }
    else
      # Get the user's project
      user_project = projects.where(user_id: project_participant.first.id).first

      # If no project... then not enrolled
      if user_project.nil? || !user_project.enrolled
        ignored << { row: row, message: "Ignoring student to withdraw, as not enrolled" }
      else
        # Withdraw...
        user_project.enrolled = false
        user_project.save
        success << { row: row, message: "Student was withdrawn" }
      end
    end
  end

  # Use the values in the CSV to set the enrolment of these
  # students to false for this unit.
  # CSV should contain just the usernames to withdraw
  def unenrol_users_from_csv(file)
    logger.info "Initiating withdraw of students from unit #{id} using CSV"

    success = []
    errors = []
    ignored = []

    data = read_file_to_str(file)

    CSV.parse(data,
              headers: true,
              header_converters: [->(i) { i.nil? ? '' : i }, :downcase, ->(hdr) { hdr.strip unless hdr.nil? }],
              converters: [->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }]).each do |row|
      # Make sure we're not looking at the header or an empty line
      next if row[0] =~ /(username)|(((unit)|(subject))_code)/

      # next if row[5] !~ /^LA\d/

      begin
        unit_code = row['unit_code']
        username  = row['username'].downcase unless row['username'].nil?

        if unit_code != code
          ignored << { row: row, message: "Invalid unit code. #{unit_code} does not match #{code}" }
          next
        end

        project_participant = User.where(username: username)

        unless project_participant
          errors << { row: row, message: "User #{username} not found" }
          next
        end
        unless project_participant.count == 1
          errors << { row: row, message: "User #{username} not found" }
          next
        end

        project_participant = project_participant.first

        user_project = projects.where(user_id: project_participant.id).first

        unless user_project
          ignored << { row: row, message: "User #{username} not enrolled in unit" }
          next
        end

        if user_project.enrolled
          user_project.enrolled = false
          user_project.save
          success << { row: row, message: "User #{username} withdrawn from unit" }
        else
          ignored << { row: row, message: "User #{username} not enrolled in unit" }
        end
      rescue Exception => e
        errors << { row: row, message: "Unexpected error: #{e.message}" }
      end
    end

    {
      success: success,
      ignored: ignored,
      errors: errors
    }
  end

  def export_users_to_csv
    streams = tutorial_streams
    grp_sets = group_sets

    CSV.generate do |csv|
      csv <<  (%w(unit_code campus username student_id preferred_name first_name last_name email spec_con_days) +
              (streams.count > 0 ? streams.map { |t| t.abbreviation } : ['tutorial']))

      active_projects
        .joins(
          :unit,
          :campus,
          'INNER JOIN users ON projects.user_id = users.id',
          'LEFT OUTER JOIN tutorial_streams ON tutorial_streams.unit_id = units.id',
          'LEFT OUTER JOIN tutorial_enrolments ON tutorial_enrolments.project_id = projects.id',
          'LEFT OUTER JOIN tutorials ON tutorial_enrolments.tutorial_id = tutorials.id'
        ).select(
          'projects.id as project_id', 'projects.spec_con_days as spec_con_days', 'users.student_id as student_id', 'users.username as username', 'users.first_name as first_name',
          'users.last_name as last_name', 'users.email as email', 'users.nickname as nickname', 'campuses.abbreviation as campus_abbreviation',
          # Get tutorial for each stream in unit
          *streams.map { |s| "MAX(CASE WHEN tutorials.tutorial_stream_id = #{s.id} OR tutorials.tutorial_stream_id IS NULL THEN tutorials.abbreviation ELSE NULL END) AS tutorial_#{s.id}" },
          # Get tutorial for case when no stream
          "MAX(CASE WHEN tutorial_streams.id IS NULL THEN tutorials.abbreviation ELSE NULL END) AS tutorial"
        ).group(
          'projects.id', 'student_id', 'username', 'first_name', 'nickname', 'last_name', 'email', 'campus_abbreviation'
        ).each do |row|
          csv << escape_spreadsheet_formulas([
            code,
            row['campus_abbreviation'],
            row['username'],
            row['student_id'],
            row['nickname'],
            row['first_name'],
            row['last_name'],
            row['email'],
            row['spec_con_days']
          ] + [1].map do
                if streams.empty?
                  [row['tutorial']]
                else
                  streams.map { |ts| row["tutorial_#{ts.id}"] }
                end
              end.flatten)
        end
    end
  end

  def export_learning_outcome_to_csv(include_tlos: false)
    CSV.generate do |row|
      row << LearningOutcome.csv_header
      unit_outcomes = learning_outcomes
      task_outcomes = if include_tlos
                        task_definitions.map(&:learning_outcomes).flatten
                      else
                        []
                      end

      all_outcomes = (unit_outcomes + task_outcomes).uniq

      all_outcomes.each do |outcome|
        outcome.add_csv_row row
      end
    end
  end

  def export_feedback_chips_to_csv(include_tlos: false)
    CSV.generate do |row|
      row << Feedback::FeedbackChip.csv_header
      unit_outcomes = learning_outcomes
      task_outcomes = if include_tlos
                        task_definitions.map(&:learning_outcomes).flatten
                      else
                        []
                      end

      all_outcomes = (unit_outcomes + task_outcomes).uniq
      all_outcomes.each do |outcome|
        outcome.feedback_chips.each do |chip|
          chip.add_csv_row row
        end
      end
    end
  end

  def export_title
    code
  end

  def import_outcomes_from_csv(file)
    result = {
      success: [],
      errors: [],
      ignored: []
    }

    data = read_file_to_str(file)

    CSV.parse(data,
              headers: true,
              header_converters: [->(i) { i.nil? ? '' : i }, :downcase, ->(hdr) { hdr.strip unless hdr.nil? }],
              converters: [->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }]).each do |row|
      # Make sure we're not looking at the header or an empty line
      next if row[0] =~ /unit_code/

      begin
        LearningOutcome.create_from_csv(self, nil, row, result)
      rescue Exception => e
        result[:errors] << { row: row, message: e.message.to_s }
      end
    end

    result
  end

  # Import the actual groups from a csv - no students...
  def import_groups_from_csv(group_set, file)
    success = []
    errors = []
    ignored = []

    logger.info "Starting import of group for #{group_set.name} for #{code}"

    data = read_file_to_str(file)

    CSV.parse(data,
              headers: true,
              header_converters: [->(i) { i.nil? ? '' : i }, :downcase, ->(hdr) { hdr.strip unless hdr.nil? }],
              converters: [->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }]).each do |row|
      next if row[0] =~ /^(group_name)|(name)/ # Skip header

      begin
        missing = missing_headers(row, %w(group_name tutorial capacity_adjustment))
        if missing.count > 0
          errors << { row: row, message: "Missing headers: #{missing.join(', ')}" }
          next
        end

        change = ''

        # Get name from csv
        group_name = row['group_name'].strip unless row['group_name'].nil?

        # Find or create the group object
        grp = group_set.groups.find_or_create_by(name: group_name)

        # Find the tutorial
        tutorial_abbr = row['tutorial'].strip unless row['tutorial'].nil?
        tutorial = tutorial_with_abbr(tutorial_abbr)

        if tutorial.nil?
          change += ' Created new tutorial.'

          campus_data = row['campus'].strip unless row['campus'].nil?
          campus = Campus.find_by('abbreviation = :name OR name = :name', name: campus_data)

          tutorial = add_tutorial(
            'Monday',
            '8:00am',
            'TBA',
            main_convenor_user,
            campus,
            nil, # capacity
            tutorial_abbr
          )
        end

        # If it is new we need to load details from the csv
        if grp.new_record?
          # Get group details
          change += ' Created new group.'
        end

        # Update group details
        grp.tutorial = tutorial
        grp.capacity_adjustment = row['capacity_adjustment'].strip.to_i unless row['capacity_adjustment'].nil?
        grp.save!

        success << { row: row, message: "Setup #{grp.name}.#{change}" }
      rescue Exception => e
        errors << { row: row, message: e.message }
      end
    end

    {
      success: success,
      ignored: ignored,
      errors: errors
    }
  end

  def import_student_groups_from_csv(group_set, file)
    success = []
    errors = []
    ignored = []

    logger.info "Starting import of group for #{group_set.name} for #{code}"

    data = read_file_to_str(file)

    CSV.parse(data,
              headers: true,
              header_converters: [->(i) { i.nil? ? '' : i }, :downcase, ->(hdr) { hdr.strip unless hdr.nil? }],
              converters: [->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }]).each do |row|
      next if row[0] =~ /^(group_name)|(name)/ # Skip header

      begin
        missing = missing_headers(row, %w(group_name username))
        if missing.count > 0
          errors << { row: row, message: "Missing headers: #{missing.join(', ')}" }
          next
        end

        # Get name from csv
        group_name = row['group_name'].strip unless row['group_name'].nil?

        # Find or create the group object
        grp = group_set.groups.find_by(name: group_name)

        if row['username'].nil?
          ignored << { row: row, message: "#{change}Skipping row with missing username" }
          next
        end

        username = row['username'].downcase.strip unless row['username'].nil?

        user = User.where(username: username).first

        if user.nil?
          errors << { row: row, message: "Unable to find user #{username}" }
          next
        end

        project = students.where('user_id = :id', id: user.id).first

        if project.nil?
          errors << { row: row, message: "Student #{username} is not enrolled in #{code}" }
          next
        end

        if group_set.keep_groups_in_same_class && !project.enrolled_in?(grp.tutorial)
          project.enrol_in(grp.tutorial)
        end

        grp.add_member(project)

        success << { row: row, message: "Added #{username} to #{grp.name}." }
      rescue Exception => e
        errors << { row: row, message: e.message }
      end
    end

    {
      success: success,
      ignored: ignored,
      errors: errors
    }
  end

  # Export all groups in the group set
  def export_groups_to_csv(group_set)
    CSV.generate do |row|
      row << %w(group_name capacity_adjustment tutorial campus)
      group_set.groups.each do |grp|
        row << [grp.name, grp.capacity_adjustment, grp.tutorial.abbreviation, grp.tutorial.campus.present? ? grp.tutorial.campus.abbreviation : '']
      end
    end
  end

  # Export all students in groups
  def export_student_groups_to_csv(group_set)
    CSV.generate do |row|
      row << %w(group_name username)
      group_set.groups.each do |grp|
        grp.projects.each do |project|
          row << [grp.name, project.student.username]
        end
      end
    end
  end

  # def import_tutorials_from_csv(file)
  #   CSV.foreach(file) do |row|
  #     next if row[0] =~ /Subject Code/ # Skip header

  #     class_type, abbrev, day, time, location, tutor_username = row[2..-1]
  #     next if class_type !~ /Lab/

  #     add_tutorial(day, time, location, tutor_username, abbrev)
  #   end
  # end

  def add_tutorial(day, time, location, tutor, campus, capacity, abbrev, tutorial_stream = nil)
    tutor_role = unit_roles.where('user_id=:user_id', user_id: tutor.id).first
    return nil if tutor_role.nil? || tutor_role.role == Role.student

    Tutorial.create!(unit_id: id, campus: campus, capacity: capacity, abbreviation: abbrev) do |tutorial|
      tutorial.meeting_day      = day
      tutorial.meeting_time     = time
      tutorial.meeting_location = location
      tutorial.unit_role_id     = tutor_role.id
      tutorial.tutorial_stream  = tutorial_stream unless tutorial_stream.nil?
    end
  end

  # First day of the week is sunday...
  def date_for_week_and_day(week, day)
    return nil if week.nil? || day.nil? || learning_module?

    if teaching_period.present?
      teaching_period.date_for_week_and_day(week, day)
    else
      day_num = Date::ABBR_DAYNAMES.index day.titlecase
      return nil if day_num.nil?

      start_day_num = start_date.wday

      start_date + (week - 1).weeks + (day_num - start_day_num).days
    end
  end

  def week_number(date)
    return nil if date.nil? || start_date.nil?

    if teaching_period.present?
      teaching_period.week_number(date)
    else
      target_date = date.to_date
      unit_start_date = start_date.to_date
      ((target_date - unit_start_date).to_i / 7).floor + 1
    end
  end

  def import_tasks_from_csv(file)
    success = []
    errors = []
    ignored = []

    data = read_file_to_str(file)

    prerequisites_by_task = {}

    rows = CSV.parse(data,
                     headers: true,
                     header_converters: [->(i) { i.nil? ? '' : i }, :downcase, ->(hdr) { hdr.strip.tr(' ', '_').to_sym unless hdr.nil? }],
                     converters: [->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }])

    # Place modules first so we can recognise their current abbreviations, including inherited prerequisites.
    module_rows, local_rows = rows.partition { |row| row[:module_task_definition_id].present? || row[:module_unit_id].present? }
    module_abbreviations = nil

    (module_rows + local_rows).each do |row|
      next if ['Task Name', 'name'].include?(row[0].to_s.strip) # Skip header rows

      begin
        missing = missing_headers(row, TaskDefinition.required_csv_columns)
        if missing.count > 0
          errors << { row: row, message: "Missing headers: #{missing.join(', ')}" }
          next
        end

        message = TaskDefinition.transaction(requires_new: true) do
          definition, _, result = TaskDefinition.task_def_for_csv_row(self, row)
          raise ArgumentError, result unless definition

          unless definition.module_task_definition_id?
            module_abbreviations ||= module_abbreviations_for_csv(module_rows)
            prerequisites_by_task[definition] = local_prerequisites_from_csv(definition, row, module_abbreviations)
          end
          result
        end
        success << { row: row, message: message }
      rescue StandardError => e
        errors << { row: row, message: e.message }
      end
    end

    # Ordinary prerequisites can refer to standalone tasks appearing later in the file.
    prerequisites_by_task.each do |td, prerequisites_list|
      begin
        prerequisites_list.each do |prerequisite|
          abbreviation = prerequisite['abbreviation']
          prerequisite_td = task_definitions.find_by(abbreviation: abbreviation)
          task_status_id = prerequisite['task_status_id'].to_i

          if prerequisite_td.nil?
            errors << {
              row: "TaskDef '#{td.abbreviation}' prerequisites: #{prerequisites_list}",
              message: "Unable to find prerequisite task definition with abbreviation #{abbreviation}."
            }
            next
          end

          TaskPrerequisite.create!({
            task_definition_id: td.id,
            prerequisite: prerequisite_td,
            task_status_id: task_status_id
          })
        end
      rescue StandardError => e
        errors << { row: "TaskDef '#{td.abbreviation}' prerequisites: #{prerequisites_list}", message: e.message }
      end
    end

    {
      success: success,
      ignored: ignored,
      errors: errors
    }
  end

  def task_definitions_csv
    TaskDefinition.to_csv(self, task_definitions)
  end

  def tutorials_csv
    Tutorial.to_csv(tutorials.includes(:tutorial_stream, :campus, { unit_role: :user }).order(:abbreviation))
  end

  def tutorial_streams_csv
    TutorialStream.to_csv(tutorial_streams.includes(:activity_type).order(:abbreviation))
  end

  # Import tutorial streams from a CSV (see TutorialStream.csv_columns).
  # Rows are matched to existing streams by abbreviation, the unique key. Streams are never deleted.
  # The expected workflow is download CSV -> edit -> upload, so cells are rarely blank; a blank
  # cell keeps the stream's current value, but a new stream needs both a name and an activity type.
  def import_tutorial_streams_from_csv(file)
    results = { success: [], ignored: [], errors: [] }

    csv = parse_import_csv(file)

    # Older exports do not include a category.
    missing = TutorialStream.csv_columns - csv.headers - ['category']
    if missing.any?
      results[:errors] << { row: csv.headers, message: "Missing headers: #{missing.join(', ')}" }
      return results
    end

    seen_abbreviations = []

    csv.each do |row|
      abbreviation, name, activity_type_text, category = TutorialStream.csv_columns.map { |col| unescape_spreadsheet_formula(row[col]&.strip).presence }

      if abbreviation.nil?
        results[:errors] << { row: row, message: 'Abbreviation cannot be empty.' }
        next
      end

      if seen_abbreviations.include?(abbreviation)
        results[:errors] << { row: row, message: "Stream #{abbreviation} appears more than once in the file." }
        next
      end
      seen_abbreviations << abbreviation

      activity_type, lookup_error = tutorial_stream_csv_activity_type(activity_type_text)
      if lookup_error
        results[:errors] << { row: row, message: lookup_error }
        next
      end

      category = category&.downcase
      if category && !TutorialStream.categories.key?(category)
        results[:errors] << { row: row, message: "Unknown category '#{category}' -- use one of: #{TutorialStream.categories.keys.join(', ')}" }
        next
      end

      begin
        tutorial_stream = tutorial_streams.find_by(abbreviation: abbreviation)
        outcome, message = if tutorial_stream
                             update_tutorial_stream_from_csv(tutorial_stream, name, activity_type, category)
                           else
                             create_tutorial_stream_from_csv(abbreviation, name, activity_type, category)
                           end
        results[outcome] << { row: row, message: message }
      rescue ActiveRecord::RecordInvalid => e
        results[:errors] << { row: row, message: e.record.errors.full_messages.to_sentence }
      rescue StandardError => e
        results[:errors] << { row: row, message: e.message }
      end
    end

    results
  end

  # Import tutorials from a CSV (see Tutorial.csv_columns).
  # Rows are matched to existing tutorials by abbreviation. Tutorials are never deleted.
  # Tutorial streams must already exist - import them first with the tutorial streams CSV.
  # As with streams, a blank cell keeps an existing tutorial's current value. A new tutorial needs a
  # stream, meeting day, time and location; a blank tutor defaults to the unit's main convenor.
  def import_tutorials_from_csv(file)
    results = { success: [], ignored: [], errors: [] }

    csv = parse_import_csv(file)

    missing = Tutorial.csv_columns - csv.headers
    if missing.any?
      results[:errors] << { row: csv.headers, message: "Missing headers: #{missing.join(', ')}" }
      return results
    end

    seen_abbreviations = []

    csv.each do |row|
      values = Tutorial.csv_columns.index_with { |col| unescape_spreadsheet_formula(row[col]&.strip).presence }
      abbreviation = values['abbreviation']

      if abbreviation.nil?
        results[:errors] << { row: row, message: 'Abbreviation cannot be empty.' }
        next
      end

      if seen_abbreviations.include?(abbreviation)
        results[:errors] << { row: row, message: "Tutorial #{abbreviation} appears more than once in the file." }
        next
      end
      seen_abbreviations << abbreviation

      found, lookup_error = tutorial_csv_lookups(values)
      if lookup_error
        results[:errors] << { row: row, message: lookup_error }
        next
      end

      begin
        tutorial = tutorials.find_by(abbreviation: abbreviation)
        outcome, message = Tutorial.transaction do
          tutorial.nil? ? create_tutorial_from_csv(values, found) : update_tutorial_from_csv(tutorial, values, found)
        end
        results[outcome] << { row: row, message: message }
      rescue ActiveRecord::RecordInvalid => e
        results[:errors] << { row: row, message: e.record.errors.full_messages.to_sentence }
      rescue StandardError => e
        results[:errors] << { row: row, message: e.message }
      end
    end

    results
  end

  def task_definitions_by_grade
    # Need to search as relation is already ordered
    TaskDefinition.where(unit_id: id).order('target_grade ASC, start_date ASC, abbreviation ASC')
  end

  def tutorial_stream_abbr
    tutorial_streams.map { |ts| ts.abbreviation }
  end

  AUTOMATED_STATUS_WINDOW = 30.seconds
  OVERSEER_MAX_QUEUE_WAIT = 24.hours
  LATE_SUBMISSION_WINDOW = 5.seconds
  STAFF_CORRECTION_WINDOW = 1.minute

  # Match a run once on the stored task before attributing its status comment to a teaching unit.
  # Matching independently in each unit could classify another tutor's manual change as automated.
  def overseer_status_comment_ids
    work_ids = tasks.select('COALESCE(tasks.module_task_id, tasks.id)')
    assessments = OverseerAssessment.where(task_id: work_ids).where.not(result_task_status: nil)
    runs_by_task = assessments.order(:created_at, :id).pluck(:task_id, :result_task_status, :created_at).group_by(&:first)
    matches = Set.new
    return matches if runs_by_task.empty?

    staff_comments = TaskStatusComment.joins(task: :project)
                                     .where(task_id: assessments.select(:task_id))
                                     .where.not(task_status_id: nil)
                                     .where('task_comments.user_id <> projects.user_id')
                                     .order(:created_at, :id)
                                     .pluck(:id, :task_id, :task_status_id, :created_at)
                                     .group_by { |row| row[1] }

    runs_by_task.each do |task_id, runs|
      runs.each_with_index do |(_, result, started_at), index|
        ends_at = [runs[index + 1]&.last, started_at + OVERSEER_MAX_QUEUE_WAIT].compact.min
        match = staff_comments.fetch(task_id, []).find do |_, _, status_id, created_at|
          created_at >= started_at && created_at < ends_at && TaskStatus.id_to_key(status_id).to_s == result
        end
        matches << match.first if match
      end
    end
    matches
  end
  private :overseer_status_comment_ids

  # Heuristic: staff status comments near an automated comment, matching an overseer run's result, or set by a late submission count as automated.
  def status_comment_counts_by_source
    student_ids = projects.pluck(:user_id).to_set
    markers = TaskComment.for_teaching_tasks(tasks)
                         .where("task_comments.comment LIKE '**Automated comment%' OR task_comments.content_type = ?", DiscussTimeoutComment.expired)
                         .pluck('tasks.id', :created_at)
                         .group_by(&:first)

    comments = TaskStatusComment.for_teaching_tasks(tasks)
                                .where.not(task_status_id: nil)
                                .order(:created_at, :id)
                                .pluck(:id, 'tasks.id', :user_id, :task_status_id, :created_at)
                                .group_by { |row| row[1] }

    ready_id = TaskStatus.ready_for_feedback.id
    late_status_ids = [TaskStatus.time_exceeded.id, TaskStatus.assess_in_portfolio.id]
    overseer_comment_ids = overseer_status_comment_ids

    counts = Hash.new { |hash, key| hash[key] = Hash.new(0) }

    comments.each do |task_id, rows|
      submission_times = rows.filter_map { |_, _, _, status_id, time| time if status_id == ready_id }
      marker_times = markers.fetch(task_id, []).map(&:last)
      events = rows.map do |id, _, user_id, status_id, created_at|
        student = student_ids.include?(user_id)
        automated = !student && (
          overseer_comment_ids.include?(id) ||
          marker_times.any? { |time| (time - created_at).abs <= AUTOMATED_STATUS_WINDOW } ||
          (late_status_ids.include?(status_id) &&
            submission_times.any? { |time| created_at.between?(time, time + LATE_SUBMISSION_WINDOW) })
        )
        { status_id: status_id, created_at: created_at, automated: automated, staff_manual: !student && !automated }
      end

      count_status_events(counts[task_id], events, marker_times, ready_id)
    end

    counts
  end

  def count_status_events(task_counts, events, marker_times, ready_id)
    # Staff correcting themselves: of quick successive manual staff changes, only the last counts.
    events = events.reject.with_index do |event, index|
      following = events[index + 1]
      event[:staff_manual] && following&.dig(:staff_manual) && following[:created_at] - event[:created_at] <= STAFF_CORRECTION_WINDOW
    end

    events.each_with_index do |event, index|
      task_counts["#{TaskStatus.id_to_key(event[:status_id])}_#{event[:automated] ? 'automated' : 'manual'}"] += 1
      next unless event[:status_id] == ready_id

      following = events[index + 1]
      # Failed overseer tests without a status change still leave an automated comment before the next status.
      bounced = following&.dig(:automated) ||
                marker_times.any? { |time| time >= event[:created_at] && (following.nil? || time <= following[:created_at]) }
      task_counts[bounced ? 'ready_for_feedback_auto_bounced' : 'ready_for_feedback_reached_tutor'] += 1
    end
  end

  def times_tasks_have_been_assessed
    status_keys = (2..15).map { |id| TaskStatus.id_to_key(id).to_s }
    source_columns = status_keys.flat_map { |key| ["#{key}_manual", "#{key}_automated"] } +
                     %w[ready_for_feedback_auto_bounced ready_for_feedback_reached_tutor]
    source_counts = status_comment_counts_by_source

    CSV.generate() do |csv|
      # Add headers
      csv << [
        'Tutorial',
        'Tutor',
        'Student Username',
        'Student Name',
        'Project ID',
        'Enrolled',
        'Task Definition',
        'Task ID',
        'complete',
        'need_help',
        'fix_and_resubmit',
        'redo',
        'discuss',
        'demonstrate',
        'ready_for_feedback',
        'discussed_in_class',
        *source_columns
      ]

      tasks
      .joins(:task_definition)
      .joins("INNER JOIN users ON users.id = projects.user_id")
      .joins("LEFT OUTER JOIN (#{tutorial_enrolment_subquery}) as sq ON sq.project_id = projects.id AND (sq.tutorial_stream_id = task_definitions.tutorial_stream_id OR sq.tutorial_stream_id IS NULL)")
      .joins("LEFT JOIN tutorials ON tutorials.id = sq.tutorial_id")
      .select(
        "tutorials.abbreviation AS tutorial_abbreviation",
        "tutorials.unit_role_id as unit_role_id",
        "users.username AS username",
        "users.first_name AS first_name",
        "users.last_name AS last_name",
        "tasks.project_id AS project_id",
        "IF(projects.enrolled, 'TRUE', 'FALSE') AS enrolled",
        "task_definitions.abbreviation AS task_abbr",
        "tasks.id AS task_id",
        "(SELECT COUNT(*) FROM task_engagements te WHERE te.task_id = tasks.id AND te.engagement = 'Complete') AS complete_count",
        "(SELECT COUNT(*) FROM task_engagements te WHERE te.task_id = tasks.id AND te.engagement = 'Need Help') AS need_help_count",
        "(SELECT COUNT(*) FROM task_engagements te WHERE te.task_id = tasks.id AND te.engagement = 'Fix and Resubmit') AS fix_and_resubmit_count",
        "(SELECT COUNT(*) FROM task_engagements te WHERE te.task_id = tasks.id AND te.engagement = 'Redo') AS redo_count",
        "(SELECT COUNT(*) FROM task_engagements te WHERE te.task_id = tasks.id AND te.engagement = 'Discuss') AS discuss_count",
        "(SELECT COUNT(*) FROM task_engagements te WHERE te.task_id = tasks.id AND te.engagement = 'Demonstrate') AS demonstrate_count",
        "(SELECT COUNT(*) FROM task_engagements te WHERE te.task_id = tasks.id AND te.engagement = 'Ready for Feedback') AS ready_for_feedback_count",
        "(SELECT COUNT(*) FROM task_comments tc WHERE #{TaskComment.placement_join_condition('tc')} AND tc.content_type = 'discussed_in_class') AS discussed_in_class_count",
      )
      .group("tasks.id, task_definitions.abbreviation, tutorials.id, users.id, projects.enrolled")
      .each do |row|
        csv << [
          row["tutorial_abbreviation"],
          row["unit_role_id"].present? ? UnitRole.find(row["unit_role_id"]).user.name : "",
          row["username"],
          "#{row['first_name']} #{row['last_name']}",
          row["project_id"],
          row["enrolled"],
          row["task_abbr"],
          row["task_id"],
          row["complete_count"],
          row["need_help_count"],
          row["fix_and_resubmit_count"],
          row["redo_count"],
          row["discuss_count"],
          row["demonstrate_count"],
          row["ready_for_feedback_count"],
          row["discussed_in_class_count"],
          *source_columns.map { |column| source_counts.dig(row["task_id"], column) || 0 }
        ]
      end
    end
  end


  def days_awaiting_feedback_by_tutorial_csv
    CSV.generate() do |csv|
      # Add headers
      csv << [
        'Tutorial',
        'Tutor',
        'Username',
        'Student Name',
        'Project ID',
        'Task Definition',
        'Task ID',
        'Days Awaiting Feedback',
        'Days Awaiting Feedback (Incl. Breaks)'
      ]

      # Add data
      rows = tasks
             .includes(project: { unit: { teaching_period: :breaks } })
             .joins(:task_definition)
             .joins('INNER JOIN users ON users.id = projects.user_id')
             .joins("LEFT OUTER JOIN (#{tutorial_enrolment_subquery}) as sq ON sq.project_id = projects.id AND (sq.tutorial_stream_id = task_definitions.tutorial_stream_id OR sq.tutorial_stream_id IS NULL)")
             .joins('LEFT JOIN tutorials ON tutorials.id = sq.tutorial_id')
             .select(
               'users.username AS username',
               'users.first_name AS first_name',
               'users.last_name AS last_name',
               'tasks.id as task_id',
               'task_definitions.abbreviation as task_abbr',
               'tasks.project_id as project_id',
               'tasks.submission_date',
               'tutorial_id',
               'tutorials.unit_role_id as unit_role_id',
               'tutorials.abbreviation AS tutorial_abbreviation'
             )
             .group('tasks.id', 'task_definitions.abbreviation', 'tasks.project_id', 'tutorial_id', 'unit_role_id', 'tasks.submission_date')
             .where(projects: { enrolled: true })
             .where(task_status: TaskStatus.ready_for_feedback)
             .to_a

      unit_roles_by_id = UnitRole.includes(:user).where(id: rows.map(&:unit_role_id).compact.uniq).index_by(&:id)

      rows
        .sort_by { |row| [row.unit_role_id || Float::INFINITY, -row.days_awaiting_feedback] }
        .each do |row|
          csv << [
            row['tutorial_abbreviation'],
            row.unit_role_id.present? ? unit_roles_by_id[row.unit_role_id]&.user&.name.to_s : '',
            row['username'],
            "#{row['first_name']} #{row['last_name']}",
            row['project_id'],
            row['task_abbr'],
            row['task_id'],
            row.days_awaiting_feedback,
            row.calendar_days_awaiting_feedback
          ]
      end
    end
  end

  def task_completion_csv
    task_completion_csv_generator()
  end

  def task_completion_csv_generator(task_status_uses_id: false)
    task_def_by_grade = task_definitions_by_grade
    streams = tutorial_streams
    grp_sets = group_sets
    base_headers = [
      'Student ID',
      'Username',
      'Student Name',
    ]
    base_headers << 'Campus'
    base_headers.push(
      'Target Grade',
      'Email',
      'Portfolio',
      'Grade',
      'Rationale',
      'Assessor',
    )

    CSV.generate() do |csv|
      # Add header row
      csv << (base_headers +
             (streams.count > 0 ? streams.map { |t| t.abbreviation } : ['Tutorial']) +
             grp_sets.map(&:name) +
             task_def_by_grade.map do |task_definition|
               result = [task_definition.abbreviation]
               result << "#{task_definition.abbreviation} grade" if task_definition.is_graded?
               result << "#{task_definition.abbreviation} stars" if task_definition.has_stars?
               result << "#{task_definition.abbreviation} contribution" if task_definition.is_group_task?
               result
             end.flatten)

      # Add projects data
      # Get the details to fetch for each task definition...
      td_select = task_def_by_grade.map do |td|
        result = []
        if task_status_uses_id
          result << "MAX(CASE WHEN tasks.task_definition_id = #{td.id} THEN (CASE WHEN tasks.task_status_id IS NULL THEN #{TaskStatus.not_started.id} ELSE tasks.task_status_id END) ELSE NULL END) AS status_#{td.id}"
        else
          result << "MAX(CASE WHEN tasks.task_definition_id = #{td.id} THEN (CASE WHEN task_statuses.name IS NULL THEN 'Not Started' ELSE task_statuses.name END) ELSE NULL END) AS status_#{td.id}"
        end
        result << "MAX(CASE WHEN tasks.task_definition_id = #{td.id} THEN tasks.grade ELSE NULL END) AS grade_#{td.id}" if td.is_graded?
        result << "MAX(CASE WHEN tasks.task_definition_id = #{td.id} THEN tasks.quality_pts ELSE NULL END) AS stars_#{td.id}" if td.has_stars?
        result << "MAX(CASE WHEN tasks.task_definition_id = #{td.id} THEN tasks.contribution_pts ELSE NULL END) AS people_#{td.id}" if td.is_group_task?
        result
      end.flatten

      group_table_alias = 'task_completion_groups'

      # Query across all projects, joined to task's via definitions to ensure all definitions are covered
      active_projects
        .joins(
          :unit,
          'INNER JOIN users ON projects.user_id = users.id',
          'LEFT OUTER JOIN campuses ON campuses.id = projects.campus_id',
          'INNER JOIN task_definitions ON task_definitions.unit_id = units.id',
          'LEFT OUTER JOIN tutorial_streams ON tutorial_streams.unit_id = units.id',
          'LEFT OUTER JOIN tutorial_enrolments ON tutorial_enrolments.project_id = projects.id',
          'LEFT OUTER JOIN tutorials ON tutorials.id = tutorial_enrolments.tutorial_id AND (tutorials.tutorial_stream_id = tutorial_streams.id OR tutorials.tutorial_stream_id IS NULL)',
          'LEFT OUTER JOIN tasks ON tasks.task_definition_id = task_definitions.id AND projects.id = tasks.project_id',
          'LEFT OUTER JOIN task_statuses ON tasks.task_status_id = task_statuses.id',
          'LEFT OUTER JOIN group_memberships ON group_memberships.project_id = projects.id AND group_memberships.active = TRUE',
          "LEFT OUTER JOIN #{Group.quoted_table_name} #{group_table_alias} ON #{group_table_alias}.id = group_memberships.group_id"
        ).select(
          'projects.id as project_id', 'users.student_id as student_id', 'users.username as username', 'users.first_name as first_name', 'projects.assessor_id as project_assessor',
          'users.last_name as last_name', 'campuses.abbreviation as campus_abbreviation', 'projects.target_grade', 'users.email as email', 'compile_portfolio', 'portfolio_production_date', 'grade', 'grade_rationale',
          *td_select,
          # Get tutorial for each stream in unit
          *streams.map { |s| "MAX(CASE WHEN tutorials.tutorial_stream_id = #{s.id} OR tutorials.tutorial_stream_id IS NULL THEN tutorials.abbreviation ELSE NULL END) AS tutorial_#{s.id}" },
          # Get tutorial for case when no stream
          "MAX(CASE WHEN tutorial_streams.id IS NULL THEN tutorials.abbreviation ELSE NULL END) AS tutorial",
          *grp_sets.map { |gs| "MAX(CASE WHEN #{group_table_alias}.group_set_id = #{gs.id} THEN #{group_table_alias}.name ELSE NULL END) AS grp_#{gs.id}" }
        ).group(
          'projects.id', 'student_id', 'username', 'first_name', 'last_name', 'campus_abbreviation', 'target_grade', 'email', 'compile_portfolio', 'portfolio_production_date', 'grade', 'grade_rationale'
        ).each do |row|
          student_details = [
            row['student_id'],
            row['username'],
            "#{row['first_name']} #{row['last_name']}",
          ]
          student_details << row['campus_abbreviation']

          csv << (student_details + [
            grade_label(row['target_grade']),
            row['email'],
            row['portfolio_production_date'].present? && !row['compile_portfolio'] && File.exist?(FileHelper.student_portfolio_path(self, row['username'], create: true)),
            row['grade'] > 0 ? row['grade'] : nil,
            row['grade_rationale'],
            row['project_assessor']
          ] + [1].map do
            if streams.empty?
              [row['tutorial']]
            else
              streams.map { |ts| row["tutorial_#{ts.id}"] }
            end
          end.flatten + grp_sets.map do |gs|
            row["grp_#{gs.id}"]
          end + task_def_by_grade.map do |td|
            if task_status_uses_id
              result = [row["status_#{td.id}"].nil? ? TaskStatus.not_started.id : row["status_#{td.id}"].to_i]
            else
              result = [row["status_#{td.id}"].nil? ? TaskStatus.not_started.name : row["status_#{td.id}"]]
            end
            result << grade_abbreviation(row["grade_#{td.id}"]) if td.is_graded?
            result << row["stars_#{td.id}"] if td.has_stars?
            result << row["people_#{td.id}"] if td.is_group_task?
            result
          end.flatten)
        end
    end
  end

  def staff_notes_csv
    CSV.generate() do |csv|
      # Add headers
      csv << [
        'Student Username',
        'Project ID',
        'Student Name',
        'Staff Note',
        'Created',
        'Author Name',
        'Author Username',
      ]

      StaffNote.joins(project: :unit)
        .where(units: { id: id })
        .order('projects.id', 'created_at')
        .each do |row|
          csv << [
            row.project.student.username,
            row.project.id.to_s,
            row.project.student.name,
            row.note,
            row.created_at.localtime,
            row.user.name,
            row.user.username,
          ]
        end
    end
  end

  def import_staff_notes_from_csv(file, author_id, progress_callback: nil)
    success = []
    errors = []
    ignored = []
    author = User.find(author_id)

    csv = CSV.new(File.read(file), headers: true,
                                   header_converters: [->(i) { i.nil? ? '' : i }, :downcase, ->(hdr) { hdr.strip unless hdr.nil? }],
                                   converters: [->(i) { i.nil? ? '' : i }, ->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }])
    unless csv.header_row?
      errors << { row: [], message: "Header row missing" }
      return { success: success, ignored: ignored, errors: errors }
    end

    csv.shift
    total_rows = csv.read.size
    progress_callback&.call(message: "Importing staff notes", rows_processed: 0, total_rows: total_rows)

    CSV.foreach(file, headers: true,
                      header_converters: [->(i) { i.nil? ? '' : i }, :downcase, ->(hdr) { hdr.strip unless hdr.nil? }],
                      converters: [->(i) { i.nil? ? '' : i }, ->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }]).with_index(1) do |row, row_count|
      progress_callback&.call(message: "Importing staff notes", rows_processed: row_count, total_rows: total_rows)

      begin
        missing = missing_headers(row, ['comment'])
        unless row.headers.include?('username') || row.headers.include?('login_id')
          missing << 'username or login_id'
        end
        if missing.any?
          errors << { row: row, message: "Missing headers: #{missing.join(', ')}" }
          next
        end

        username = row['username']&.strip
        login_id = row['login_id']&.strip
        comment = row['comment']&.strip

        if username.blank? && login_id.blank?
          errors << { row: row, message: "Username or login_id is required" }
          next
        end

        if comment.blank?
          errors << { row: row, message: "Comment is required" }
          next
        end

        username_user = User.find_by(username: username.downcase) if username.present?
        login_id_user = User.find_by(login_id: login_id) if login_id.present?

        if username.present? && username_user.nil?
          errors << { row: row, message: "Could not find user with username #{username}" }
          next
        end

        if login_id.present? && login_id_user.nil?
          errors << { row: row, message: "Could not find user with login_id #{login_id}" }
          next
        end

        if username_user && login_id_user && username_user != login_id_user
          errors << { row: row, message: "Username and login_id do not match the same user" }
          next
        end

        student = username_user || login_id_user
        project = projects.find_by(user: student)
        if project.nil?
          errors << { row: row, message: "Student is not enrolled in unit" }
          next
        end

        if project.staff_notes.last&.note == comment
          ignored << { row: row, message: "Staff note already exists" }
          next
        end

        project.add_staff_note(author, comment)
        success << { row: row, message: "Staff note added for #{student.username}" }
      rescue Exception => e
        errors << { row: row, message: e.message }
      end
    end

    {
      success: success,
      ignored: ignored,
      errors: errors
    }
  end

  def get_portfolio_zip_filename(current_user)
    filename = FileHelper.sanitized_filename("portfolios-#{code}-#{current_user.username}")
    "#{FileHelper.tmp_file(filename)}.zip"
  end

  #
  # Create a temp zip file with all student portfolios
  #
  def get_portfolio_zip(current_user, progress_callback: nil)
    # Get a temp file path
    portfolio_zip_name = get_portfolio_zip_filename(current_user)

    # All active projects with a compiled portfolio
    portfolio_projects = active_projects.select(&:portfolio_available)
    if File.exist?(portfolio_zip_name)
      progress_callback&.call(
        message: "Initialising portfolio download",
        total_rows: portfolio_projects.count,
        rows_processed: portfolio_projects.count
      )
      return portfolio_zip_name
    end

    progress_callback&.call(
      message: "Adding portfolios to archive",
      total_rows: portfolio_projects.count,
      rows_processed: 0
    )

    partial_result = "#{portfolio_zip_name}.partial-#{SecureRandom.hex(8)}"
    processed_count = 0

    begin
      Zip::OutputStream.open(partial_result) do |zip|
        portfolio_projects.each do |project|
          # Starting the next entry finalises the previous one. Report progress
          # only after that finalisation, not merely after feeding it data.
          dst_path = FileHelper.sanitized_path(
            project.target_grade_desc.to_s,
            "#{project.student.username}-portfolio (#{project.tutors_and_tutorial})"
          ) + '.pdf'
          zip.put_next_entry(dst_path)

          if processed_count.positive?
            progress_callback&.call(message: "Adding portfolios to archive", rows_processed: processed_count)
          end

          File.open(project.portfolio_path, 'rb') { |portfolio| IO.copy_stream(portfolio, zip) }
          processed_count += 1
        end
      end

      # Closing finalises the last PDF and writes the central directory. Publish
      # the completed archive before reporting 100% to the job monitor.
      FileUtils.mv(partial_result, portfolio_zip_name)
      progress_callback&.call(message: "Adding portfolios to archive", rows_processed: processed_count)
    ensure
      FileUtils.rm_f(partial_result)
    end

    portfolio_zip_name
  end

  #
  # Create a temp zip file with all task resources
  #
  def get_task_resources_zip
    # Get a temp file path
    result = FileHelper.tmp_file("task-resources-#{code}.zip")

    return result if File.exist?(result)

    # Create a new zip
    Zip::File.open(result, create: true) do |zip|
      task_definitions.each do |td|
        if td.has_task_sheet?
          dst_path = FileHelper.sanitized_filename(td.abbreviation.to_s) + '.pdf'
          zip.add(dst_path, td.task_sheet)
        end

        if td.has_task_resources?
          linked_resource = td.linked_task_resource

          if linked_resource && !td.task_resource_zip?(linked_resource)
            dst_path = File.join(
              FileHelper.sanitized_filename(td.abbreviation.to_s),
              FileHelper.sanitized_filename(linked_resource[:filename])
            )
            zip.add(dst_path, linked_resource[:path])
          else
            dst_path = FileHelper.sanitized_filename(td.abbreviation.to_s) + '.zip'
            resource_path = linked_resource ? linked_resource[:path] : td.task_resources
            zip.add(dst_path, resource_path)
          end
        end
      end
    end # zip
    result
  end

  #
  # Create a temp zip file with all submission PDFs for a task
  #
  def task_submissions_pdf_zip_path(current_user, td)
    FileHelper.tmp_file("submissions-#{code}-#{id}-#{td.abbreviation}-#{current_user.username}-pdfs.zip")
  end

  def task_submissions_cache_current?(path, td, signature)
    return false unless File.file?(path)

    latest_project_update = td.tasks.joins(:project).maximum('projects.updated_at')
    return false if File.mtime(path) < [td.updated_at, latest_project_update].compact.max

    # Enrolment can change within the same database timestamp as the cached archive.
    Zip::File.open(path) { |zip| zip.comment == signature }
  rescue Zip::Error, Errno::ENOENT
    false
  end

  def get_task_submissions_pdf_zip(current_user, td, progress_callback: nil)
    # Get a temp file path
    result = task_submissions_pdf_zip_path(current_user, td)

    tasks_with_files = td.related_tasks_with_files
    zip_root_path = "#{td.abbreviation}-pdfs"
    pdf_entries = tasks_with_files.each_with_object({}) do |task, entries|
      path_part = if td.is_group_task? && task.group
                    task.group.name.to_s
                  else
                    task.student.username.to_s
                  end

      entries[File.join(zip_root_path, "#{path_part}.pdf")] = task.final_pdf_path
    end

    total_pdfs = pdf_entries.count
    signature = Digest::SHA256.hexdigest(pdf_entries.sort.to_json)
    if task_submissions_cache_current?(result, td, signature)
      cached_at = File.mtime(result)
      if pdf_entries.values.all? { |path| File.file?(path) && File.mtime(path) <= cached_at }
        progress_callback&.call(message: 'Initialising submission PDFs download', total_rows: total_pdfs, rows_processed: total_pdfs)
        return result
      end
    end

    progress_callback&.call(
      message: "Adding submission PDFs to archive",
      total_rows: total_pdfs,
      rows_processed: 0
    )

    partial_result = "#{result}.partial-#{SecureRandom.hex(8)}"
    processed_count = 0

    begin
      Zip::OutputStream.open(partial_result) do |zip|
        zip.comment = signature
        pdf_entries.each do |zip_path, pdf_path|
          # Starting the next entry finalises the previous one. Report progress
          # only after that finalisation, not merely after feeding it data.
          zip.put_next_entry(zip_path)
          progress_callback&.call(message: "Adding submission PDFs to archive", rows_processed: processed_count) if processed_count.positive?

          File.open(pdf_path, 'rb') { |pdf| IO.copy_stream(pdf, zip) }
          processed_count += 1
        end
      end

      # Closing the output stream finalises the last entry and writes the
      # central directory, so 100% now means the archive is genuinely ready.
      FileUtils.mv(partial_result, result)
      progress_callback&.call(message: "Adding submission PDFs to archive", rows_processed: processed_count)
    ensure
      FileUtils.rm_f(partial_result)
    end

    result
  end

  #
  # Create a temp zip file with all submissions for a task
  #
  def task_submissions_zip_path(current_user, td)
    FileHelper.tmp_file("submissions-#{code}-#{id}-#{td.abbreviation}-#{current_user.username}-named-files.zip")
  end

  def get_task_submissions_zip(current_user, td, progress_callback: nil)
    # Get a temp file path
    result = task_submissions_zip_path(current_user, td)

    tasks_with_files = td.related_tasks_with_files
    submissions = tasks_with_files.each_with_object({}) do |task, entries|
      path_part = if td.is_group_task? && task.group
                    task.group.name.to_s
                  else
                    task.student.username.to_s
                  end

      # Group tasks can expose the same underlying submission through multiple
      # student tasks. Match the old extracted-directory behaviour by retaining
      # one archive per output folder.
      entries[path_part] = task
    end

    missing_submissions = []
    submissions.reject! do |path_part, task|
      missing = !File.file?(task.zip_file_path_for_done_task)
      missing_submissions << "#{path_part} (task #{task.id})" if missing
      missing
    end
    logger.warn "Skipping missing submission archives: #{missing_submissions.join(', ')}" if missing_submissions.any?

    signature = Digest::SHA256.hexdigest(submissions.transform_values(&:id).sort.to_json)
    cache_current = missing_submissions.empty? && task_submissions_cache_current?(result, td, signature) &&
                    submissions.values.all? do |task|
                      source = task.zip_file_path_for_done_task
                      File.file?(source) && File.mtime(result) >= File.mtime(source)
                    end

    if cache_current
      progress_callback&.call(
        message: "Initialising submission files download",
        total_rows: submissions.count,
        rows_processed: submissions.count
      )
      return result
    end

    progress_callback&.call(
      message: "Adding submission files to archive",
      total_rows: submissions.count,
      rows_processed: 0
    )

    zip_root_path = "#{td.abbreviation}-submissions"
    partial_result = "#{result}.partial-#{SecureRandom.hex(8)}"
    processed_count = 0

    begin
      Zip::OutputStream.open(partial_result) do |output_zip|
        output_zip.comment = signature
        submissions.each do |path_part, task|
          Zip::File.open(task.zip_file_path_for_done_task) do |submission_zip|
            submission_zip.each do |entry|
              next if entry.name_is_directory?

              # Done archives store files below a task-id folder. The aggregate
              # archive replaces that folder with the student or group name.
              relative_path = task.download_filename_for(entry.name)
              aggregate_entry = entry.dup
              aggregate_entry.name = File.join(zip_root_path, path_part, relative_path)
              output_zip.copy_raw_entry(aggregate_entry)
            end
          end

          processed_count += 1
          if processed_count < submissions.count
            progress_callback&.call(
              message: "Adding submission files to archive",
              rows_processed: processed_count
            )
          end
        end

        if missing_submissions.any?
          output_zip.put_next_entry(File.join(zip_root_path, 'missing-submissions.txt'))
          output_zip.write("Submission files were unavailable for:\n#{missing_submissions.join("\n")}\n")
        end
      end

      # ZIP entries are copied in their existing compressed form. Closing only
      # writes headers and the central directory; publish before reporting 100%.
      FileUtils.mv(partial_result, result)
      progress_callback&.call(
        message: "Adding submission files to archive",
        rows_processed: processed_count
      )
    ensure
      FileUtils.rm_f(partial_result)
    end

    result
  end

  #
  # Get all of the related tasks
  #
  def tasks_for_definition(task_def)
    tasks.where(task_definition_id: task_def.id)
  end

  def import_task_files_from_zip(zip_file)
    task_path = FileHelper.task_file_dir_for_unit self, create = true

    result = {
      success: [],
      errors: [],
      ignored: []
    }

    Zip::File.open(zip_file) do |zip|
      zip.each do |file|
        next unless file.file? # Skip folders

        file_name = File.basename(file.name)
        extension = File.extname(file.name)
        if %w[.pdf .zip].include?(extension)
          found = false
          # sort task definitions by longest abbreviation to ensure longest matches
          task_definitions.sort_by { |td| -td.abbreviation.size }.each do |td|
            next unless /^#{td.abbreviation}/ =~ file_name

            dest = "#{task_path}#{FileHelper.sanitized_filename(td.abbreviation)}#{extension}"
            td.reject_program_change! if td.inherited_from_program?
            file.extract(File.basename(dest), destination_directory: File.dirname(dest)) { true }
            FileUtils.chmod(0o644, dest)
            ProgramTaskFiles.publish!(td)
            result[:success] << { row: file.name, message: "Added as task #{td.abbreviation}" }
            found = true

            # Update task resources in turn it in
            td.send_group_attachments_to_tii if extension == '.zip' && td.tii_checks?
            break
          end

          unless found
            result[:errors] << { row: file.name, message: 'Unable to find a task with matching abbreviation.' }
          end
        else
          result[:ignored] << { row: file.name, message: 'Unknown file type.' }
        end
      end
    end

    result
  end

  def tasks_as_hash(data)
    task_ids = data.map(&:task_id).uniq
    data.map do |t|
      {
        id: t.task_id,
        project_id: t.project_id,
        task_definition_id: t.task_definition_id,
        tutorial_id: t.tutorial_id,
        status: TaskStatus.id_to_key(t.status_id),
        completion_date: t.completion_date,
        submission_date: t.submission_date,
        # Only the inbox query computes this -- other callers fall back to the raw date
        waiting_since: t.has_attribute?('waiting_since') ? t.waiting_since : t.submission_date,
        times_assessed: t.times_assessed,
        grade: t.grade,
        quality_pts: t.quality_pts,
        num_new_comments: t.number_unread,
        similarity_flag: t.similar_to_count > 0,
        pinned: t.pinned,
        has_extensions: t.has_extensions,
        has_submission_requests: t.has_submission_requests,
      }
    end
  end

  def tutorial_enrolment_subquery
    tutorial_enrolments
      .joins(:tutorial)
      .select('tutorials.tutorial_stream_id as tutorial_stream_id', 'tutorials.id as tutorial_id', 'project_id', 'tutorials.unit_role_id as unit_role_id').to_sql
  end

  # SQL condition for comments that count towards staff unread counts
  def staff_inbox_comment_condition(table)
    staff_attention = TaskComment.attention_audiences.fetch('staff')
    "#{TaskComment.placement_join_condition(table)} " \
      "AND (#{table}.attention_audience IS NULL OR #{table}.attention_audience = #{staff_attention}) " \
      "AND (#{table}.type IS NULL OR #{table}.type <> 'TaskStatusComment') " \
      "AND (#{table}.content_type IS NULL OR (#{table}.content_type <> 'plan' " \
      "AND #{table}.content_type <> 'discussed_in_class'))"
  end

  #
  # Return all tasks from the database for this unit and given user
  #
  def get_all_tasks_for(user, my_tutorials_only = false)
    unread_comment = '(COALESCE(crc.last_read_comment_id, 0) < task_comments.id ' \
                     'AND COALESCE(tutor_crc.last_read_comment_id, 0) < task_comments.id ' \
                     "AND task_comments.user_id <> #{user.id.to_i})"
    similarity_stats = TaskSimilarity
                       .select('task_id', 'COUNT(*) AS similarity_count', 'SUM(flagged) AS flagged_count')
                       .group(:task_id)
                       .to_sql
    result = student_tasks.
              joins(:task_status).
              joins("LEFT OUTER JOIN (#{tutorial_enrolment_subquery}) as sq ON sq.project_id = projects.id AND (sq.tutorial_stream_id = task_definitions.tutorial_stream_id OR sq.tutorial_stream_id IS NULL)").
              joins("LEFT JOIN unit_roles task_tutor_roles ON task_tutor_roles.id = COALESCE(sq.unit_role_id, #{main_convenor_id.to_i})").
              joins("LEFT JOIN comment_read_cursors crc ON crc.task_id = COALESCE(tasks.module_task_id, tasks.id) AND crc.user_id = #{user.id.to_i}").
              joins('LEFT JOIN comment_read_cursors tutor_crc ON tutor_crc.task_id = COALESCE(tasks.module_task_id, tasks.id) ' \
                    'AND tutor_crc.user_id = task_tutor_roles.user_id').
              joins("LEFT JOIN task_comments ON #{staff_inbox_comment_condition('task_comments')}").
              joins("LEFT JOIN task_pins ON task_pins.task_id = tasks.id AND task_pins.user_id = #{user.id}").
              joins("LEFT JOIN (#{similarity_stats}) task_similarity_stats ON task_similarity_stats.task_id = tasks.id").
              select(
                'sq.tutorial_id AS tutorial_id',
                'sq.tutorial_stream_id AS tutorial_stream_id',
                'tasks.id',
                "SUM(case when #{unread_comment} AND task_comments.id IS NOT NULL " \
                'then COALESCE(task_similarity_stats.similarity_count, 1) else 0 end) as number_unread',
                'COUNT(distinct task_pins.task_id) != 0 as pinned',
                "SUM(case when task_comments.date_extension_assessed IS NULL AND task_comments.type = 'ExtensionComment' AND NOT task_comments.id IS NULL THEN 1 ELSE 0 END) > 0 as has_extensions",
                "SUM(case when task_comments.submission_assessed_at IS NULL AND task_comments.type = 'SubmissionComment' AND NOT task_comments.id IS NULL THEN 1 ELSE 0 END) > 0 as has_submission_requests",
                'project_id',
                'tasks.id as task_id',
                'task_definition_id',
                'task_definitions.start_date as start_date',
                'task_statuses.id as status_id',
                'completion_date',
                'times_assessed',
                'submission_date',
                'tasks.grade as grade',
                'quality_pts',
                'COALESCE(MAX(task_similarity_stats.flagged_count), 0) AS similar_to_count'
              ).
              group(
                'sq.tutorial_id',
                'sq.tutorial_stream_id',
                'task_statuses.id',
                'tasks.project_id',
                'tasks.id',
                'tasks.task_definition_id',
                'task_definitions.start_date',
                'tasks.completion_date',
                'tasks.times_assessed',
                'tasks.submission_date',
                'tasks.grade',
                'tasks.quality_pts'
              )
    if my_tutorials_only
      unit_role = unit_role_for(user)
      unless unit_role.nil?
        result = result.where('sq.unit_role_id = :unit_role_id', unit_role_id: unit_role.id)
      end
    end

    result
  end

  #
  # Return the tasks that are waiting for feedback
  #
  def tasks_awaiting_feedback(user)
    get_all_tasks_for(user)
      .where('task_statuses.id IN (:ids)', ids: [TaskStatus.discuss, TaskStatus.rediscuss, TaskStatus.attention_required, TaskStatus.redo, TaskStatus.demonstrate, TaskStatus.fix_and_resubmit])
      .order('task_definition_id')
  end

  #
  # Return the tasks that should be listed under a tutor's task inbox.
  #
  # Thses tasks are:
  #   - those that have the ready for feedback (rff) state, or
  #   - where new student comments are > 0
  #
  # Ready for feedback tasks are sorted by submission date. Tasks included
  # because of unread comments are sorted by their oldest unread comment so
  # follow-up comments do not reset how long the task has been waiting.
  #
  def tasks_for_task_inbox(user, my_students_only = false)
    unread_comment = '(COALESCE(crc.last_read_comment_id, 0) < task_comments.id ' \
                     'AND COALESCE(tutor_crc.last_read_comment_id, 0) < task_comments.id ' \
                     "AND task_comments.user_id <> #{user.id.to_i})"
    oldest_unread_comment_at = "MIN(CASE WHEN #{unread_comment} " \
                               'AND task_comments.id IS NOT NULL THEN task_comments.created_at END)'
    inbox_date = "CASE WHEN task_statuses.id = #{TaskStatus.ready_for_feedback.id} " \
                 "THEN COALESCE(submission_date, #{oldest_unread_comment_at}) " \
                 "ELSE COALESCE(#{oldest_unread_comment_at}, submission_date) END"
    inbox_statuses = [TaskStatus.ready_for_feedback, TaskStatus.need_help]
    # Skip tasks that cannot match the HAVING below before their comments are joined
    inbox_candidate = 'tasks.task_status_id IN (:ids) ' \
                      'OR EXISTS (SELECT 1 FROM task_pins inbox_pins WHERE inbox_pins.task_id = tasks.id AND inbox_pins.user_id = :user_id) ' \
                      "OR EXISTS (SELECT 1 FROM task_comments unread_comments WHERE #{staff_inbox_comment_condition('unread_comments')} " \
                      'AND unread_comments.id > COALESCE(crc.last_read_comment_id, 0) ' \
                      'AND unread_comments.id > COALESCE(tutor_crc.last_read_comment_id, 0) ' \
                      'AND unread_comments.user_id <> :user_id)'
    get_all_tasks_for(user, my_students_only)
      .where(inbox_candidate, ids: inbox_statuses, user_id: user.id)
      .select(Arel.sql("#{inbox_date} AS waiting_since"))
      .having("MAX(task_statuses.id) IN (:ids) OR COUNT(task_pins.task_id) > 0 OR SUM(case when #{unread_comment} AND task_comments.id IS NOT NULL then COALESCE(task_similarity_stats.similarity_count, 1) else 0 end) > 0", ids: inbox_statuses)
      .order(Arel.sql("pinned DESC, #{inbox_date} ASC, task_definition_id ASC, tasks.id ASC"))
  end

  # The hourly job is the only writer of last_tutor_feedback_at. Keep recently
  # marked tasks in the candidate set so they become eligible after 15 minutes.
  def moderation_candidate_ids(refresh: false)
    Rails.cache.fetch("units/#{id}/moderation_candidates/v1", expires_in: 1.hour, force: refresh) do
      active_moderation_tasks.where.not(moderated_tasks: { moderation_type: :escalation })
                             .where('tasks.last_tutor_feedback_at > COALESCE(moderated_tasks.last_moderated_date, ?)', Time.zone.at(0))
                             .distinct.pluck(:id)
    end
  end

  #
  # Return the tasks that have been selected to be moderated by the tutor's mentor
  #
  # Tasks are included when a ModeratedTask exists and has not been dismissed, and either
  # - The task has been escalated, or
  # - The latest feedback TaskComment from the task's tutor is at least 15 minutes old
  #   and was added after the task was last moderated.
  #
  # The API shows escalations first, then tasks with the oldest feedback.
  #
  def tasks_for_moderation(user)
    role = unit_role_for(user)
    all_staff = user.has_admin_capability? || role&.role == Role.convenor
    return student_tasks.none unless all_staff || role

    # Escalations appear immediately. Recheck state, enrolments, mentor assignments
    # and feedback dates on every read, even when the candidate IDs are cached.
    escalations = active_moderation_tasks.where(moderated_tasks: { moderation_type: :escalation }).pluck(:id)
    queue = active_moderation_tasks.where(id: moderation_candidate_ids + escalations)
                                   .joins(:task_definition, project: { tutorial_enrolments: :tutorial })
                                   .where(projects: { enrolled: true })
                                   .where('tutorials.tutorial_stream_id = task_definitions.tutorial_stream_id OR tutorials.tutorial_stream_id IS NULL')
                                   .where(<<~SQL.squish, cutoff: 15.minutes.ago, epoch: Time.zone.at(0))
                                     moderated_tasks.moderation_type = 'escalation' OR
                                       (tasks.last_tutor_feedback_at <= :cutoff AND
                                        tasks.last_tutor_feedback_at > COALESCE(moderated_tasks.last_moderated_date, :epoch))
                                   SQL
                                   .distinct
    return queue if all_staff

    queue.where(tutorials: { unit_role_id: staff.where(mentor_id: role.id).select(:id) })
  end

  def active_moderation_tasks
    tasks.joins(:moderated_task).where(moderated_tasks: { state: %i[open waiting_for_new_feedback] })
  end
  private :active_moderation_tasks

  #
  # Return the number of tasks that are waiting for feedback past the unit's feedback threshold setting and have not yet been claimed.
  #
  def overflow_available_to_claim_count
    now = Time.zone.now
    # Filter by submission date first, then exclude breaks for each student's campus.
    tasks = student_tasks.where(task_status_id: TaskStatus.ready_for_feedback.id,
                                submission_date: ..feedback_overflow_threshold_days.days.ago(now))
                         .preload(:overflow_task_claim, project: [:campus, { unit: { teaching_period: :breaks } }])
    tasks.find_each.count do |task|
      task.days_awaiting_feedback(now) >= feedback_overflow_threshold_days && task.active_overflow_task_claim.nil?
    end
  end

  #
  # Return the tasks that have been waiting for feedback the longest (past the unit's feedback threshold setting)
  #
  # Tasks that are included are:
  # - If the task is ready for feedback
  # - Has been submitted more than {{ unit.feedback_overflow_threshold_days }} days ago
  # - Has not been claimed by another tutor
  #
  # Tasks claimed by the current user will be shown first, then sorted by showing oldest submitted tasks first
  #
  def tasks_for_overflow_marking(user)
    threshold     = feedback_overflow_threshold_days.days.ago
    unit_role_id  = unit_role_for(user)&.id

    tasks = student_tasks
              .includes(overflow_task_claim: :claimed_by_unit_role)
              .where(projects: { unit_id: id })
              .joins(:task_definition)
              .where(tasks: { task_status_id: TaskStatus.ready_for_feedback.id })
              .where('tasks.submission_date <= ?', threshold)
              .select(
                'tasks.id AS task_id',
                'tasks.project_id',
                'tasks.task_definition_id',
                '(SELECT te.tutorial_id
                      FROM tutorial_enrolments te
                      WHERE te.project_id = tasks.project_id
                      ORDER BY te.created_at DESC
                      LIMIT 1) AS tutorial_id',
                'tasks.task_status_id AS status_id',
                'tasks.completion_date',
                'tasks.submission_date',
                'tasks.times_assessed',
                'tasks.grade',
                'tasks.quality_pts',
                '0 AS number_unread',
                '0 AS similar_to_count',
                'false AS pinned',
                'false AS has_extensions',
                'false AS has_submission_requests',
                'tasks.*'
          )
              .distinct
              .to_a

    # Filter out tasks claimed by someone else (active claim only)
    tasks = tasks.select do |task|
      claim = task.active_overflow_task_claim
      claim.nil? || claim.claimed_by_unit_role_id == unit_role_id
    end

    # Sort:
    # 1) tasks claimed by current user (active claim) first
    # 2) then oldest submission first
    tasks.sort_by! do |task|
      claim = task.active_overflow_task_claim
      claimed_by_me = claim && claim.claimed_by_unit_role_id == unit_role_id ? 0 : 1
      [claimed_by_me, task.submission_date]
    end

    tasks
  end

  #
  # Return stats on the number of students in each status for each task / tutorial
  #
  # Returns a map:
  #   task_def_id => {
  #     tutorial_id => [ { :status=> :not_started, :num=>1}, ... ],
  #     tutorial_id => [ { :status=> :not_started, :num=>1}, ... ], ...
  #   },
  #   task_def_id => { ... }
  #
  def task_status_stats
    data = student_tasks
           .joins(:task_status)
           .joins('LEFT OUTER JOIN tutorial_enrolments ON tutorial_enrolments.project_id = projects.id')
           .joins('LEFT OUTER JOIN tutorials ON tutorials.id = tutorial_enrolments.tutorial_id AND (tutorials.tutorial_stream_id = task_definitions.tutorial_stream_id OR tutorials.tutorial_stream_id IS NULL)')
           .select('tutorials.tutorial_stream_id AS stream_id', 'tutorial_enrolments.tutorial_id AS tutorial_id', 'task_definition_id', 'task_statuses.id as status_id', 'COUNT(tasks.id) as num_tasks')
           .where('task_status_id > 1')
           .group('stream_id', 'tutorial_id', 'tasks.task_definition_id', 'status_id')
           .map do |r|
      {
        tutorial_stream_id: r.stream_id,
        tutorial_id: r.tutorial_id,
        task_definition_id: r.task_definition_id,
        status: TaskStatus.id_to_key(r.status_id),
        num: r.num_tasks
      }
    end

    # Calculate not started...
    tutorials.each do |t|
      task_definitions.each do |td|
        count = data.select { |r| r[:task_definition_id] == td.id && r[:tutorial_id] == t.id }.map { |r| r[:num] }.inject(:+)
        count = 0 unless count

        num = t.projects.where('projects.enrolled = TRUE AND projects.target_grade >= :grade', grade: td.target_grade).count
        num = 0 unless num

        next unless num - count > 0

        data << {
          tutorial_stream_id: t.tutorial_stream_id,
          tutorial_id: t.id,
          task_definition_id: td.id,
          status: :not_started,
          num: num - count
        }
      end
    end

    result = {}

    task_definitions.each do |td|
      result[td.id] = {}
    end

    data.each do |e|
      unless result[e[:task_definition_id]].key? e[:tutorial_id]
        result[e[:task_definition_id]][e[:tutorial_id]] = []
      end

      result[e[:task_definition_id]][e[:tutorial_id]] << { tutorial_stream_id: e[:tutorial_stream_id], status: e[:status], num: e[:num] }
    end

    result
  end

  #
  # Returns an array of { tutorial_id: id, grade: g, num: n } -- showing the number of students
  # aiming for a grade in this indicated unit.
  #
  def student_target_grade_stats
    data = active_projects
           .joins('LEFT OUTER JOIN tutorial_enrolments ON tutorial_enrolments.project_id = projects.id')
           .joins('LEFT OUTER JOIN tutorials ON tutorials.id = tutorial_enrolments.tutorial_id')
           .select('tutorials.tutorial_stream_id as tutorial_stream_id, tutorial_enrolments.tutorial_id as tutorial_id, projects.target_grade, COUNT(projects.id) as num').group('tutorial_enrolments.tutorial_id, tutorials.tutorial_stream_id, projects.target_grade')
           .order('tutorial_enrolments.tutorial_id, projects.target_grade')
           .map { |r| { tutorial_id: r.tutorial_id, tutorial_stream_id: r.tutorial_stream_id, grade: r.target_grade, num: r.num } }
  end

  #
  # Returns only active units
  #
  def self.active_units
    Unit.where(active: true)
  end

  #
  # Returns the basic data used in calculating the student task completion stats
  #
  def _student_task_completion_data_base
    data = student_tasks
           .joins('LEFT OUTER JOIN tutorial_enrolments ON tutorial_enrolments.project_id = tasks.project_id')
           .joins('LEFT OUTER JOIN tutorials ON tutorials.id = tutorial_enrolments.tutorial_id AND (tutorials.tutorial_stream_id = task_definitions.tutorial_stream_id OR tutorials.tutorial_stream_id IS NULL)')
           .select('tutorials.tutorial_stream_id as tutorial_stream_id', 'tutorial_enrolments.tutorial_id as tutorial_id', 'projects.target_grade as target_grade', 'tasks.project_id', 'Count(tasks.id) as num')
           .where('task_status_id = :complete', complete: TaskStatus.complete.id)
           .group('tutorial_enrolments.tutorial_id', 'tutorials.tutorial_stream_id', 'projects.target_grade', 'tasks.project_id')
           .order('tutorial_enrolments.tutorial_id')
    data.map { |r| { tutorial_id: r.tutorial_id, tutorial_stream_id: r.tutorial_stream_id, grade: r.target_grade, project: r.project_id, num: r.num } }
  end

  def _calculate_task_completion_stats(data)
    values = data.map { |r| r[:num] }

    if values.present?
      values.sort!

      median_value = if values.length.even?
                       ((values[values.length / 2] + values[(values.length / 2) - 1]) / 2.0).round(1)
                     else
                       values[values.length / 2]
                     end

      lower_value = values[values.length * 3 / 10]
      upper_value = values[values.length * 8 / 10]

      {
        median: median_value,
        lower: lower_value,
        upper: upper_value,
        min: values.first,
        max: values.last
      }
    else
      {
        median: 0,
        lower: 0,
        upper: 0,
        min: 0,
        max: 0
      }
    end
  end

  #
  # Returns a map with min, max, lower, upper, and median task completion data.
  # i.e. how many tasks students have completed
  #
  def student_task_completion_stats
    data = _student_task_completion_data_base

    result = {}
    result[:unit] = _calculate_task_completion_stats(data)
    result[:tutorial] = {}
    result[:grade] = {}

    tutorials.each do |t|
      result[:tutorial][t.id] = _calculate_task_completion_stats(data.select { |r| r[:tutorial_id] == t.id })
    end

    for i in grade_values do
      result[:grade][i] = _calculate_task_completion_stats(data.select { |r| r[:grade] == i })
    end

    result
  end

  def student_grades_csv
    CSV.generate do |row|
      row << %w(unit_code username student_id target_grade submitted_grade portfolio_submission_date portfolio_production_date has_portfolio spec_con_days grade rationale assessor assessor_id)
      active_projects.each do |project|
        row << [project.unit.code, project.student.username, project.student.student_id, project.target_grade, project.submitted_grade, project.portfolio_submission_date, project.portfolio_production_date, project.portfolio_exists?, project.spec_con_days, project.grade, project.grade_rationale, project.assessor&.name, project.assessor&.id]
      end
    end
  end

  # Used to calculate the number of assessment each tutor has performed
  def tutor_assessment_csv
    # Module progress mirrors times_assessed, but only the teaching task that was marked records the engagement.
    local_assessments = TaskEngagement.staff_assessments.where('task_engagements.task_id = tasks.id').select('COUNT(*)')
    total = "SUM(CASE WHEN tasks.module_task_id IS NULL THEN tasks.times_assessed ELSE (#{local_assessments.to_sql}) END)"

    CSV.generate() do |csv|
      csv << [
        'Username',
        'Tutor Name',
        'Total Tasks Assessed'
      ]

      tasks
        .joins(:task_definition, project: [{ tutorial_enrolments: { tutorial: { unit_role: :user } } }])
        .where('tasks.module_task_id IS NULL OR tutorials.tutorial_stream_id IS NULL OR tutorials.tutorial_stream_id = task_definitions.tutorial_stream_id')
        .select('users.username', 'users.first_name', 'users.last_name', "#{total} AS total")
        .group('users.username', 'users.first_name', 'users.last_name')
        .each do |r|
          csv << [r.username, "#{r.first_name} #{r.last_name}", r.total]
        end
    end
  end

  def overflow_task_claims_csv
    CSV.generate do |csv|
      csv << [
        'Tutor who claimed',
        'Claiming Unit Role ID',
        'Original Tutor',
        'Student Username',
        'Student ID',
        'Task ID',
        'Task Definition',
        'Days Awaiting Feedback',
        'Timestamp'
      ]

      OverflowTaskClaimLog
        .where(unit_id: id)
        .includes(:claimed_by_user, :original_tutor_user, :student_user, task: :task_definition)
        .order(:claimed_at)
        .each do |claim|
          task = claim.task
          student = claim.student_user

          csv << [
            claim.claimed_by_user&.name,
            claim.claimed_by_unit_role_id,
            claim.original_tutor_user&.name,
            student&.username,
            student&.student_id,
            claim.task_id,
            task&.task_definition&.abbreviation,
            claim.days_awaiting_feedback,
            claim.claimed_at,
          ]
        end
    end
  end

  #----------------------------------------------------------------------------
  # Task updates from offline download/upload
  #----------------------------------------------------------------------------

  #
  # Defines the csv headers for batch download
  #
  def mark_csv_headers
    "Username,Name,Tutorial,Task,Student's Last Comment,Your Last Comment,Status,New Grade,New Quality,Max Quality,New Comment"
  end

  def check_mark_csv_headers
    'Username,Name,Tutorial,Task,Status,New Grade,New Quality,New Comment'
  end

  def readme_text
    path = Rails.root.join("public/resources/marking_package_readme.txt")
    File.read path
  end

  #
  # Generates a download package of the given tasks
  #
  def generate_batch_task_zip(user, tasks)
    # Reject all tasks not for this unit...
    tasks = tasks.reject { |task| task.project.unit.id != id }

    output_zip = FileHelper.tmp_file("batch_ready_for_feedback_#{code}_#{user.username}.zip")

    return result if File.exist?(output_zip)

    # Create a new zip
    Zip::File.open(output_zip, create: true) do |zip|
      csv_str = mark_csv_headers

      # Add individual tasks...
      tasks.select { |t| t.group_submission.nil? }.each do |task|
        # Skip tasks that do not yet have a PDF generated
        next if task.processing_pdf?

        # Add to the template entry string
        student = task.project.student
        mark_col = if task.status == :need_help
                     'need_help'
                   else
                     'rff'
                   end

        csv_str << "\n#{student.username.tr(',', '_')},#{student.name.tr(',', '_')},#{task.project.tutorial_for(task.task_definition).abbreviation},#{task.task_definition.abbreviation.tr(',', '_')},\"#{task.last_comment_by(task.project.student).gsub(/"/, '""')}\",\"#{task.last_comment_by(user).gsub(/"/, '""')}\",#{mark_col},,,#{task.task_definition.max_quality_pts},"

        src_path = task.final_pdf_path

        next if src_path.blank?
        next unless File.exist? src_path

        # make dst path of "<student id>/<task abbrev>.pdf"
        dst_path = FileHelper.sanitized_path(task.project.student.username.to_s, "#{task.task_definition.abbreviation}-#{task.id}") + '.pdf'
        # now copy it over
        zip.add(dst_path, src_path)
      end

      # Add group tasks...
      tasks.select(&:group_submission).group_by(&:group_submission).each do |subm, tasks|
        task = tasks.first
        # Skip tasks that do not yet have a PDF generated
        next if task.processing_pdf?

        # Add to the template entry string
        grp = task.group
        next if grp.nil?

        csv_str << "\nGRP_#{grp.id}_#{subm.id},#{grp.name.tr(',', '_')},#{grp.tutorial.abbreviation},#{task.task_definition.abbreviation.tr(',', '_')},\"#{task.last_comment_not_by(user).gsub(/"/, '""')}\",\"#{task.last_comment_by(user).gsub(/"/, '""')}\",rff,,#{task.task_definition.max_quality_pts},"

        src_path = task.final_pdf_path

        next if src_path.blank?
        next unless File.exist? src_path

        # make dst path of "<student id>/<task abbrev>.pdf"
        dst_path = FileHelper.sanitized_path(grp.name.to_s, "#{task.task_definition.abbreviation}-#{task.id}") + '.pdf'
        # now copy it over
        zip.add(dst_path, src_path)
      end

      # Add marking file
      zip.get_output_stream('marks.csv') { |f| f.puts csv_str }

      # Add readme file
      zip.get_output_stream('readme.txt') { |f| f.puts readme_text }
    end
    output_zip
  end

  #
  # Update the tasks status from the csv and email students
  #
  def update_task_status_from_csv(user, csv_str, success, _ignored, errors)
    done = {}
    # Remove \r -- causes issues with CSV parsing (assume windows \r\n format if present)
    csv_str.encode!('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '')
    csv_str.tr!("\r", "\n")
    csv_str.gsub!("\n\n", "\n")

    valid_header = true

    # read data from CSV
    CSV.parse(csv_str, headers: true, return_headers: true,
                       header_converters: [->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '')&.downcase }],
                       converters: [->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }]).each do |task_entry|
      group = nil

      # check the header row
      if task_entry.header_row?
        # find these headers...
        check_mark_csv_headers.split(',').each do |expect_header|
          expect_header.encode!('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '').downcase!
          unless task_entry.to_hash.keys.include? expect_header
            errors << { row: task_entry, message: "Missing header '#{expect_header}', ensure first row has header information." }
            return false
          end
        end
        # go to the next row if the headers are ok
        next
      end

      # Find the related task definition
      td = task_definitions.select { |td| td.abbreviation.tr(',', '_') == task_entry['task'] }.first
      if td.nil?
        errors << { row: task_entry, message: "Unable to find task with abbreviation #{task_entry['task']}" }
        next
      end

      task = nil
      related_tasks = nil

      # get the task...
      if td.is_group_task?
        unless task_entry['username'] =~ /GRP_\d+_\d+/
          errors << { row: task_entry, message: 'Group username is in the wrong format.' }
          next
        end
        # its a group submission... so find task from group submission
        group_details = /GRP_(\d+)_(\d+)/.match(task_entry['username'])

        subm = GroupSubmission.find_by(id: group_details[2].to_i)
        if subm.nil?
          errors << { row: task_entry, message: 'Unable to find original submission for group task.' }
          next
        end

        task = subm.submitter_task
        if task.nil?
          errors << { row: task_entry, message: 'Unable to find original submission for group task.' }
          next
        end

        group = Group.find(group_details[1].to_i)
        if group.id != task.group.id
          errors << { row: task_entry, message: "Group mismatch (expected task #{td.abbreviation} to match #{task.group.name})" }
          next
        end

        related_tasks = subm.tasks
        owner_text = group.name
      else
        # its an individual task... so find from the project
        project = projects.joins(:user).where('users.username' => task_entry['username']).first
        if project.nil?
          errors << { row: task_entry, message: 'Unable to find student project for this task.' }
          next
        end

        task = project.task_for_task_definition(td)
        if task.nil?
          errors << { row: task_entry, message: "Unable to find task for #{task_entry['task']} not found" }
          next
        end

        related_tasks = [task]
        owner_text = project.user.name
      end

      unless AuthorisationHelpers.authorise? user, task, :put
        errors << { row: task_entry, error: 'You do not have permission to assess this task.' }
        next
      end

      begin
        requested_status = TaskStatus.status_for_name(task_entry['status'].to_s)
        raise "Unable to update task status to '#{task_entry['status']}'." if requested_status.nil?

        status_changed, comment_added = task.apply_batch_feedback!(
          by_user: user, status: requested_status, grade: task_entry['new grade'],
          quality: task_entry['new quality'].to_i, comment: task_entry['new comment'].to_s.strip
        )

        if status_changed || comment_added
          success << { row: task_entry, message: "Updated task #{task.task_definition.abbreviation} for #{owner_text}" } if status_changed
          success << { row: {}, message: "Added comment to #{task.task_definition.abbreviation} for #{owner_text}" } if comment_added
        end
      rescue Exception => e
        errors << { row: task_entry, message: e.message }
        next
      end

      related_tasks.each do |task|
        # add to done projects for emailing
        done[task.project] = [] if done[task.project].nil?
        done[task.project] << task
      end
    end

    true
  end

  #
  # Uploads a batch package back into doubtfire
  #
  def upload_batch_task_zip_or_csv(user, file)
    success = []
    errors = []
    ignored = []

    type = mime_type(file["tempfile"].path)

    # check mime is correct before uploading
    accept = ['text/', 'text/plain', 'text/csv', 'application/zip', 'multipart/x-gzip', 'multipart/x-zip', 'application/x-gzip', 'application/octet-stream']
    unless mime_in_list?(file["tempfile"].path, accept)
      errors << { row: {}, message: "File given is not a zip or csv file - detected #{type}" }
      return {
        success: success,
        ignored: ignored,
        errors: errors
      }
    end

    if type.start_with?('text/', 'text/plain', 'text/csv')
      update_task_status_from_csv(user, File.read(file["tempfile"].path), success, ignored, errors)
    else
      # files are extracted to a temp dir first
      batch_tmp_root = File.join(Dir.tmpdir, 'doubtfire', 'batch')
      FileUtils.mkdir_p(batch_tmp_root)
      tmp_dir = Dir.mktmpdir('batch-', batch_tmp_root)

      logger.debug "Created temp directory for batch zip at #{tmp_dir}"

      Zip::File.open(file["tempfile"].path) do |zip|
        # Find the marking file within the directory tree
        marking_file = zip.glob('**/marks.csv').first

        # No marking file found
        if marking_file.nil?
          errors << { row: {}, message: 'No marks.csv contained in zip.' }
          return {
            success: success,
            ignored: ignored,
            errors: errors
          }
        end

        # Read the csv
        csv_str = marking_file.get_input_stream.read
        csv_str.encode!('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') unless csv_str.nil?

        # Update tasks and email students
        unless update_task_status_from_csv(user, csv_str, success, ignored, errors)
          errors << { row: {}, message: 'Aborting import as mark.csv was not processed successfully.' }
          return {
            success: success,
            ignored: ignored,
            errors: errors
          }
        end

        # read keys from CSV - to check that files exist in csv
        entry_data = CSV.parse(csv_str, headers: true,
                                        header_converters: [->(i) { i.nil? ? '' : i }, :downcase],
                                        converters: [->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }])

        # Copy over the updated/marked files to the file system
        zip.each do |file|
          # Skip processing marking file
          next if ['marks.csv', 'readme.txt'].include?(File.basename(file.name))

          # Test filename pattern
          if (/.*-\d+.pdf/i =~ File.basename(file.name)) != 0
            if file.name[-1] != '/'
              ignored << { row: "File #{file.name}", message: 'Does not appear to be a task PDF.' }
            end
            next
          end
          if (/\._.*/ =~ File.basename(file.name)) == 0
            ignored << { row: "File #{file.name}", message: 'Does not appear to be a task PDF.' }
            next
          end

          # Extract the id from the filename
          task_id_from_filename = File.basename(file.name, '.pdf').split('-').last
          task = Task.find_by(id: task_id_from_filename)
          if task.nil?
            ignored << { row: "File #{file.name}", message: 'Unable to find associated task.' }
            next
          end

          # Ensure that this task's id is inside entry_data
          task_entry = entry_data.select { |t| t['task'] == task.task_definition.abbreviation.tr(',', '_') && t['username'] == task.project.user.username }.first
          if task_entry.nil?
            # error!({"error" => "File #{file.name} has a mismatch of task id ##{task.id} (this task id does not exist in marks.csv)"}, 403)
            errors << { row: "File #{file.name}", message: "Task id #{task.id} not in marks.csv" }
            next
          end

          if task.unit != self
            errors << { row: "File #{file.name}", message: 'This task does not relate to this unit.' }
            next
          end

          # Can the user assess this task?
          unless AuthorisationHelpers.authorise? user, task, :put
            errors << { row: "File #{file.name}", error: "You do not have permission to assess task with id #{task.id}" }
            next
          end

          # Read into the task's final pdf path the new file
          tmp_file = File.join(tmp_dir, File.basename(file.name))

          # get file out of zip... to tmp_file
          file.extract(File.basename(tmp_file), destination_directory: tmp_dir) { true }

          # copy tmp_file to dest
          destination_path = task.final_pdf_path(ignore_portfolio_evidence: true)

          if FileHelper.copy_pdf(tmp_file, destination_path)
            task.update(portfolio_evidence: nil) if task.portfolio_evidence.present?
            if task.group.nil?
              success << { row: "File #{file.name}", message: "Replace PDF of task #{task.task_definition.abbreviation} for #{task.student.name}" }
            else
              success << { row: "File #{file.name}", message: "Replace PDF of group task #{task.task_definition.abbreviation} for #{task.group.name}" }
            end
            FileUtils.rm tmp_file
          else
            errors << { row: "File #{file.name}", message: 'The file does not appear to be a valid PDF.' }
            next
          end
        end
      end
    end

    {
      success: success,
      ignored: ignored,
      errors: errors
    }
  ensure
    FileUtils.rm_rf(tmp_dir) if tmp_dir
  end

  def batch_feedback_csv_required_headers
    ['username', 'student id', 'status', 'comment']
  end

  def parse_batch_feedback_csv(csv_str, return_headers: false)
    CSV.parse(
      csv_str,
      headers: true,
      return_headers: return_headers,
      header_converters: [->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '')&.downcase }],
      converters: [->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }]
    )
  end

  def find_project_for_batch_feedback_csv_entry(task_entry)
    username = task_entry['username'].to_s.strip
    student_id = task_entry['student id'].to_s.strip

    return [nil, 'Provide either Username or Student ID.'] if username.blank? && student_id.blank?

    username_project = if username.present?
                         projects.joins(:user).where('LOWER(users.username) = ?', username.downcase).first
                       end
    student_id_project = if student_id.present?
                           projects.joins(:user).where(users: { student_id: student_id }).first
                         end

    if username.present? && username_project.nil? && student_id.blank?
      return [nil, "Unable to find student with username '#{username}'."]
    end

    if student_id.present? && student_id_project.nil? && username.blank?
      return [nil, "Unable to find student with student ID '#{student_id}'."]
    end

    if username_project.present? && student_id_project.present? && username_project != student_id_project
      return [nil, "Username '#{username}' and student ID '#{student_id}' refer to different students."]
    end

    project = username_project || student_id_project
    return [nil, 'Unable to find student project for this row.'] if project.nil?

    [project, nil]
  end

  def build_batch_feedback_task_rows(task_definition, csv_str, errors, zip: nil, progress_callback: nil)
    task_rows = []

    csv_str.encode!('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '')
    csv_str.tr!("\r", "\n")
    csv_str.gsub!("\n\n", "\n")

    entries = parse_batch_feedback_csv(csv_str, return_headers: true)
    total_rows = 0

    entries.each do |task_entry|
      next if task_entry.header_row?
      next if task_entry.to_hash.values.all? { |value| value.to_s.strip.blank? }

      total_rows += 1
    end

    rows_processed = 0

    progress_callback&.call(message: 'Validating batch feedback rows', total_rows: total_rows, rows_processed: 0)

    entries.each do |task_entry|
      if task_entry.header_row?
        batch_feedback_csv_required_headers.each do |expect_header|
          unless task_entry.to_hash.keys.include?(expect_header)
            errors << { row: task_entry, message: "Missing header '#{expect_header}', ensure first row has header information." }
            return nil
          end
        end
        next
      end

      next if task_entry.to_hash.values.all? { |value| value.to_s.strip.blank? }

      rows_processed += 1
      progress_callback&.call(message: 'Validating batch feedback rows', rows_processed: rows_processed)

      project, project_error = find_project_for_batch_feedback_csv_entry(task_entry)
      if project_error.present?
        errors << { row: task_entry, message: project_error }
        next
      end

      task = project.task_for_task_definition(task_definition)
      if task.nil?
        errors << { row: task_entry, message: "Unable to find task for #{task_definition.abbreviation}" }
        next
      end

      if task.group_task?
        errors << { row: task_entry, message: 'Batch feedback upload does not support group tasks.' }
        next
      end

      status = task_entry['status'].to_s.strip
      if status.blank?
        errors << { row: task_entry, message: 'Status cannot be blank.' }
        next
      end

      if TaskStatus.status_for_name(status).nil?
        errors << { row: task_entry, message: "Unable to update task status to '#{status}'." }
        next
      end

      student_entries = zip.nil? ? [] : batch_feedback_entries_for_project(zip, project)
      pdf_entries = zip.nil? ? [] : batch_feedback_named_pdf_entries_for_project(zip, project)

      if zip.present?
        if student_entries.any? && pdf_entries.empty?
          expected_identifier = batch_feedback_primary_identifier_for_project(project)
          errors << {
            row: task_entry,
            message: "Expected a PDF named #{expected_identifier}.pdf inside #{expected_identifier}'s folder."
          }
          next
        end

        if pdf_entries.length > 1
          expected_identifier = batch_feedback_primary_identifier_for_project(project)
          errors << {
            row: task_entry,
            message: "Found multiple PDFs named #{expected_identifier}.pdf inside #{expected_identifier}'s folder."
          }
          next
        end
      end

      task_rows << {
        task: task,
        project: project,
        task_entry: task_entry,
        pdf_entry: pdf_entries.first
      }
    end

    task_rows
  end

  def write_batch_feedback_csv_file(task_rows)
    file = Tempfile.new(["batch_feedback_#{id}_", '.csv'])
    file.write(build_batch_feedback_legacy_marks_csv(task_rows))
    file.rewind
    file
  end

  def upload_batch_feedback_csv(user, task_definition, file, progress_callback: nil)
    success = []
    errors = []
    ignored = []

    type = mime_type(file["tempfile"].path)

    unless mime_in_list?(file["tempfile"].path, ['text/', 'text/plain', 'text/csv', 'application/zip', 'multipart/x-gzip', 'multipart/x-zip', 'application/x-gzip', 'application/octet-stream'])
      errors << { row: {}, message: "File given is not a csv or zip file - detected #{type}" }
      return {
        success: success,
        ignored: ignored,
        errors: errors
      }
    end

    if type.start_with?('text/', 'text/plain', 'text/csv')
      task_rows = build_batch_feedback_task_rows(
        task_definition,
        File.read(file["tempfile"].path),
        errors,
        progress_callback: progress_callback
      )

      if task_rows.blank?
        return {
          success: success,
          ignored: ignored,
          errors: errors
        }
      end

      converted_csv = write_batch_feedback_csv_file(task_rows)
      progress_callback&.call(message: 'Applying batch feedback updates', total_rows: task_rows.count, rows_processed: 0)
      result = upload_batch_task_zip_or_csv(user, { 'tempfile' => converted_csv })
      result[:errors] = errors + result[:errors]
      result
    else
      upload_batch_feedback_zip(user, task_definition, file, progress_callback: progress_callback)
    end
  ensure
    converted_csv.close! if defined?(converted_csv) && converted_csv.present?
  end

  def batch_feedback_primary_identifier_for_project(project)
    project.user.student_id.to_s.strip.presence || project.user.username.to_s.strip
  end

  def batch_feedback_identifiers_for_project(project)
    [
      project.user.student_id.to_s.strip.presence,
      project.user.username.to_s.strip.presence
    ].compact.uniq
  end

  def batch_feedback_entries_for_identifier(zip, identifier)
    zip.select do |entry|
      path_parts = entry.name.split('/').reject(&:blank?)
      next false if path_parts.empty?

      if entry.name_is_directory?
        path_parts.any? { |part| part.casecmp(identifier).zero? }
      else
        path_parts[0...-1].any? { |part| part.casecmp(identifier).zero? }
      end
    end
  end

  def batch_feedback_entries_for_project(zip, project)
    batch_feedback_identifiers_for_project(project).flat_map do |identifier|
      batch_feedback_entries_for_identifier(zip, identifier)
    end.uniq
  end

  def batch_feedback_named_pdf_entries_for_identifier(zip, identifier)
    batch_feedback_entries_for_identifier(zip, identifier).select do |entry|
      next false if entry.name_is_directory?
      next false unless File.extname(entry.name).casecmp('.pdf').zero?

      File.basename(entry.name, '.pdf').casecmp(identifier).zero?
    end
  end

  def batch_feedback_named_pdf_entries_for_project(zip, project)
    batch_feedback_identifiers_for_project(project).flat_map do |identifier|
      batch_feedback_named_pdf_entries_for_identifier(zip, identifier)
    end.uniq
  end

  def build_batch_feedback_legacy_marks_csv(task_rows)
    CSV.generate do |csv|
      csv << check_mark_csv_headers.split(',')

      task_rows.each do |task_row|
        task = task_row[:task]
        project = task_row[:project]
        task_entry = task_row[:task_entry]
        tutorial = project.tutorial_for(task.task_definition)&.abbreviation.to_s

        csv << [
          project.user.username,
          project.user.name,
          tutorial,
          task.task_definition.abbreviation,
          task_entry['status'].to_s.strip,
          '',
          '',
          task_entry['comment'].to_s.strip
        ]
      end
    end
  end

  def upload_batch_feedback_zip(user, task_definition, file, progress_callback: nil)
    success = []
    errors = []
    ignored = []
    repacked_zip = Tempfile.new(["batch_feedback_#{id}_", '.zip'])

    Zip::File.open(file["tempfile"].path) do |zip|
      marking_file = zip.glob('**/marks.csv').first
      if marking_file.nil?
        errors << { row: {}, message: 'No marks.csv contained in zip.' }
        return {
          success: success,
          ignored: ignored,
          errors: errors
        }
      end

      csv_str = marking_file.get_input_stream.read
      csv_str.encode!('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') unless csv_str.nil?

      task_rows = build_batch_feedback_task_rows(task_definition, csv_str, errors, zip: zip, progress_callback: progress_callback)

      if task_rows.blank?
        return {
          success: success,
          ignored: ignored,
          errors: errors
        }
      end

      Zip::File.open(repacked_zip.path, create: true) do |output_zip|
        output_zip.get_output_stream('marks.csv') do |f|
          f.write(build_batch_feedback_legacy_marks_csv(task_rows))
        end

        progress_callback&.call(message: 'Preparing PDF replacements', total_rows: task_rows.count, rows_processed: 0)

        task_rows.each_with_index do |task_row, index|
          next if task_row[:pdf_entry].nil?

          output_name = "#{task_row[:task].task_definition.abbreviation}-#{task_row[:task].id}.pdf"
          output_zip.get_output_stream(output_name) do |f|
            f.write(task_row[:pdf_entry].get_input_stream.read)
          end

          progress_callback&.call(message: 'Preparing PDF replacements', rows_processed: index + 1)
        end
      end
    end

    result = upload_batch_task_zip_or_csv(user, { 'tempfile' => repacked_zip })
    result[:errors] = errors + result[:errors]
    result
  ensure
    repacked_zip.close! if defined?(repacked_zip) && repacked_zip.present?
  end

  def create_weekly_summary_notifications(summary_stats, recipient_ids: nil)
    return unless generate_weekly_summaries
    return unless within_last_teaching_date?(summary_stats[:week_end])

    summary_recipients = recipient_ids.presence
    student_projects = summary_recipients ? active_projects.where(user_id: summary_recipients) : active_projects
    staff_recipients = summary_recipients ? staff.where(user_id: summary_recipients) : staff
    build_staff_summaries = staff_recipients.exists?

    summary_stats[:unit] = self
    summary_stats[:tutorials] = {}
    summary_stats[:tutorial_streams] = {}
    summary_stats[:staff] ||= {}
    summary_stats[:revert_count] = 0
    summary_stats[:revert] = {}
    summary_stats[:oldest_task_days] ||= 0

    summary_stats[:unit_week_comments] = TaskComment.for_teaching_tasks(tasks)
                                                   .where(created_at: summary_stats[:week_start]...summary_stats[:week_end], content_type: :text)
                                                   .count

    summary_stats[:unit_week_engagements] = task_engagements.where("task_engagements.engagement_time > :start AND task_engagements.engagement_time < :end", start: summary_stats[:week_start], end: summary_stats[:week_end]).count

    summary_date = summary_stats[:week_end].to_date
    days_to_end_of_unit = (end_date.to_date - summary_date).to_i
    days_from_start_of_unit = (summary_date - start_date.to_date).to_i

    return if days_from_start_of_unit < 4 || days_to_end_of_unit < 0

    if build_staff_summaries
      staff.each do |ur|
        summary_stats[:staff][ur.user] ||= {}
        summary_stats[:staff][ur.user][:tasks_awaiting_feedback_count] ||= 0
        summary_stats[:staff][ur.user][:weekly_engagements_count] ||= 0
        summary_stats[:staff][ur.user][:weekly_module_assessments] ||= 0
        summary_stats[:staff][ur.user][:oldest_task_days] ||= 0
        summary_stats[:revert][ur.user] = []
      end
    end

    student_projects.each do |project|
      project.create_weekly_summary_notification(summary_stats, days_from_start_of_unit > 28 && days_to_end_of_unit > 14)
    end

    return unless build_staff_summaries

    summary_stats[:assessments] = WeeklySummaryAssessments.new(self, summary_stats[:week_start]...summary_stats[:week_end])
    summary_stats[:module_stream_ids] = task_definitions.select(&:module_task_definition_id?).to_set(&:tutorial_stream_id)

    tutorial_streams.each do |tutorial_stream|
      summary_stats[:tutorial_streams][tutorial_stream] ||= {}

      # count projects that have NO enrolment for any tutorial in this stream
      projects_in_unit = active_projects.select(:id)
      tutorial_ids_in_stream = tutorial_stream.tutorials.select(:id)
      projects_without_tutor = Project
              .where(id: projects_in_unit)
              .where(enrolled: true)
              .where.not(
                id: TutorialEnrolment
                  .where(tutorial_id: tutorial_ids_in_stream)
                  .select(:project_id)
              )
              .distinct

      summary_stats[:tutorial_streams][tutorial_stream][:num_students_without_tutors] = projects_without_tutor.count

      stream_linked_to_task_definition = task_definitions.any? { |td| td.tutorial_stream_id == tutorial_stream.id }
      summary_stats[:tutorial_streams][tutorial_stream][:stream_linked_to_task_definition] = stream_linked_to_task_definition

      # Continue if this tutorial stream is not linked to any task definition
      next unless stream_linked_to_task_definition

      row = summary_stats[:tutorial_streams][tutorial_stream][:tutorials] ||= {}

      tutorial_stream.tutorials.each do |tutorial|
          # Create new entry for tutorial row
          row = summary_stats[:tutorial_streams][tutorial_stream][:tutorials][tutorial] ||= {}
          tutorial.unit_role.populate_summary_stats(summary_stats, tutorial_stream, tutorial, row)
      end
    end

    # Group tutorials by tutor
    group_tutorials_by_tutor(summary_stats)

    staff_recipients.each do |ur|
        ur.create_weekly_summary_notification(summary_stats)
    end

    summary_stats[:staff] = {}
  end

  def group_tutorials_by_tutor(summary_stats)
    summary_stats[:tutorial_streams].each_value do |tutorial_stream_data|
      next unless tutorial_stream_data[:stream_linked_to_task_definition]
      tutorial_stream_data[:unit_roles] ||= {}

      tutorial_stream_data[:tutorials].each do |tutorial, data|
        unit_role = tutorial.unit_role
        unit_role_row = tutorial_stream_data[:unit_roles][unit_role] ||= {
          tasks_awaiting_feedback_count: 0,
          weekly_engagements_count: 0,
          weekly_module_assessments: 0,
          total_module_assessments: 0,
          total_tasks_discussed: 0,
          weekly_tasks_discussed: 0,
          oldest_task_days: 0,
          number_of_students: 0,
          total_comments: [],
          sent_comments: [],
          tutorials: 0
        }
        unit_role_row[:tasks_awaiting_feedback_count] += data[:tasks_awaiting_feedback_count]
        unit_role_row[:weekly_engagements_count] += data[:weekly_engagements_count]
        unit_role_row[:weekly_module_assessments] += data[:weekly_module_assessments]
        unit_role_row[:total_module_assessments] += data[:total_module_assessments]
        unit_role_row[:total_tasks_discussed] += data[:total_tasks_discussed].count
        unit_role_row[:weekly_tasks_discussed] += data[:weekly_tasks_discussed].count
        unit_role_row[:oldest_task_days] = [unit_role_row[:oldest_task_days], data[:oldest_task_days]].max
        unit_role_row[:number_of_students] += data[:number_of_students]
        unit_role_row[:total_comments].concat(data[:total_comments].to_a)
        unit_role_row[:sent_comments].concat(data[:sent_comments].to_a)
        unit_role_row[:tutorials] += 1
      end
    end
  end

  def archive_submissions(out)
    out.puts "Unit: #{code} - #{name}"
    projects.each do |project|
      project.archive_submissions(out)
    end
  end

  def move_files_to_archive
    FileUtils.mkdir_p FileHelper.archive_root
    FileUtils.mkdir_p FileHelper.root_portfolio_dir(archived: true)

    # Indicate unit is now archived
    update(archived: true)

    # Move work
    archive_work_path = FileHelper.unit_work_root(self, archived: :force)
    original_work_path = FileHelper.unit_work_root(self, archived: false)

    if File.exist?(original_work_path) && ! File.exist?(archive_work_path)
      FileUtils.mv(original_work_path, archive_work_path)
    end

    # Move portfolios
    archive_portfolio_path = FileHelper.unit_portfolio_dir(self, create: false, archived: :force)
    original_portfolio_path = FileHelper.unit_portfolio_dir(self, create: false, archived: false)

    if File.exist?(original_portfolio_path) && ! File.exist?(archive_portfolio_path)
      FileUtils.mv(original_portfolio_path, archive_portfolio_path)
    end

    # Move submission history
    archive_submission_history_path = FileHelper.unit_submission_history_dir(self, archived: :force)
    original_submission_history_path = FileHelper.unit_submission_history_dir(self, archived: false)

    if File.exist?(original_submission_history_path) && ! File.exist?(archive_submission_history_path)
      FileUtils.mkdir_p(FileHelper.root_submission_history_dir(archived: true))
      FileUtils.mv(original_submission_history_path, archive_submission_history_path)
    end

    # Move JPlag reports
    archive_jplag_report_path = FileHelper.unit_jplag_report_dir(self, create: false, archived: :force)
    original_jplag_report_path = FileHelper.unit_jplag_report_dir(self, create: false, archived: false)

    if File.exist?(original_jplag_report_path) && ! File.exist?(archive_jplag_report_path)
      FileUtils.mkdir_p(FileHelper.root_jplag_report_dir(archived: true))
      FileUtils.mv(original_jplag_report_path, archive_jplag_report_path)
    end
  end

  def get_tutor_times(start_date: nil, end_date: nil, timezone: nil, ignore_sessions_during_tutorials: false)
    query = MarkingSession.where(unit_id: id)


    tz = Time.zone
    tz = ActiveSupport::TimeZone[timezone] if timezone

    end_date = if end_date.present?
             tz.parse(end_date.to_s).end_of_day
               else
             tz.today.end_of_day
               end

    start_date = if start_date.present?
                   tz.parse(start_date.to_s).beginning_of_day
                 else
                   (end_date - 7.days).beginning_of_day
                 end

    query = query.where(start_time: start_date..end_date)


    query = query.where(during_tutorial: false) if ignore_sessions_during_tutorials

    # Precompute sessions grouped by user_id
    sessions_by_user = query.to_a.group_by(&:user_id).transform_values do |sessions|
      sessions.sum(&:duration_minutes)
    end
    # => { 2 => 16, 3 => 45, ... }

    # Precompute activities grouped by session_id and action
    activities_by_session = SessionActivity
      .joins(:marking_session)
      .where(marking_sessions: { unit_id: id })
      .group(:marking_session_id, :action)
      .count
    # => { [12, "assessing"] => 3, [12, "add-comment"] => 1, ... }

    # Build a mapping from session_id => user_id for quick lookup
    session_to_user = query.pluck(:id, :user_id).to_h
    # => { 12 => 2, 13 => 2, 14 => 2 }

    tutor_summary = Hash.new { |h, k| h[k] = { total_minutes: 0, assessments: 0, comments: 0 } }

    # Sum session durations per user
    sessions_by_user.each do |user_id, minutes|
      tutor_summary[user_id][:total_minutes] = minutes
    end

    # Sum activities per user
    activities_by_session.each do |(session_id, action), count|
      user_id = session_to_user[session_id]
      next unless user_id

      case action
      when "add-comment"
        tutor_summary[user_id][:comments] += count
      when "assessing"
        tutor_summary[user_id][:assessments] += count
      end
    end

    # Get names of the tutors
    users = User.where(id: tutor_summary.keys).index_by(&:id).transform_values(&:name)

    tutor_summary.map do |user_id, data|
      {
        user_id: user_id,
        tutor_name: users[user_id],
        total_minutes: data[:total_minutes],
        assessments_made: data[:assessments],
        comments_made: data[:comments]
      }
    end
  end

  def get_tutor_times_csv(start_date: nil, end_date: nil, timezone: nil, ignore_sessions_during_tutorials: false)
    summary = get_tutor_times(start_date: start_date, end_date: end_date, timezone: timezone, ignore_sessions_during_tutorials: ignore_sessions_during_tutorials)

    CSV.generate() do |csv|
      # Add headers
      csv << [
        'User ID',
        'Tutor',
        'Total Minutes',
        'Assessments',
        'Comments',
      ]


      summary.each do |row|
        csv << [
          row[:user_id].to_s,
          row[:tutor_name],
          row[:total_minutes].to_s,
          row[:assessments_made].to_s,
          row[:comments_made].to_s,
        ]
      end
    end
  end

  def capture_task_complete_stats_snapshot!(snapshot_time: Time.zone.now)
    snapshot_payload = task_completion_csv_generator(task_status_uses_id: true)

    timestamp = snapshot_time.to_i.to_s

    task_completion_snapshots
      .find_or_initialize_by(snapshot_timestamp: timestamp)
      .tap do |snapshot|
      snapshot.save!
      snapshot.store_stats!(snapshot_payload)
      refresh_task_completion_snapshot_stats!(snapshot)
    end
  end

  # Bump when the shape of a stats entry changes, so existing files are rebuilt.
  TASK_COMPLETION_SNAPSHOT_STATS_VERSION = 3

  # Path to the aggregated stats file, or nil when it is missing or outdated and needs a rebuild.
  # Checked against the small meta file so the stats themselves are never inflated per request.
  def task_completion_snapshot_stats_path
    path = FileHelper.unit_task_status_snapshot_stats_path(self, create: false)
    meta_path = FileHelper.unit_task_status_snapshot_stats_meta_path(self, create: false)
    return nil unless File.exist?(path) && File.exist?(meta_path)

    meta = JSON.parse(File.read(meta_path))
    return nil unless meta.is_a?(Hash) &&
                      meta['version'] == TASK_COMPLETION_SNAPSHOT_STATS_VERSION &&
                      meta['grade_values'] == grade_values &&
                      meta['teaching_weeks'] == snapshot_teaching_weeks &&
                      meta['snapshot_timestamps'] == TaskCompletionSnapshot.where(unit_id: id).pluck(:snapshot_timestamp).sort

    path
  rescue JSON::ParserError
    nil
  end

  # A file in an older format, or built for other grade values, can only be rebuilt, never merged into.
  def task_completion_snapshot_stats_mergeable?
    meta_path = FileHelper.unit_task_status_snapshot_stats_meta_path(self, create: false)
    return false unless File.exist?(meta_path)

    meta = JSON.parse(File.read(meta_path))
    meta.is_a?(Hash) && meta['version'] == TASK_COMPLETION_SNAPSHOT_STATS_VERSION &&
      meta['grade_values'] == grade_values && meta['teaching_weeks'] == snapshot_teaching_weeks
  rescue JSON::ParserError
    false
  end

  # Writes the aggregated file. Stats for an already captured snapshot never change, so passing the
  # snapshot that just changed merges it in rather than re-parsing every other CSV.
  def refresh_task_completion_snapshot_stats!(changed_snapshot = nil, &progress)
    path = FileHelper.unit_task_status_snapshot_stats_path(self, create: true)

    entries =
      if changed_snapshot.present? && File.exist?(path) && task_completion_snapshot_stats_mergeable?
        JSON.parse(Zlib::GzipReader.open(path, &:read)).reject { |entry| entry['snapshot_timestamp'] == changed_snapshot.snapshot_timestamp } +
          [changed_snapshot.aggregated_stats_entry]
      else
        task_completion_snapshots.reload.map.with_index do |snapshot, index|
          entry = snapshot.aggregated_stats_entry
          progress&.call(index + 1)
          entry
        end
      end

    entries = entries.sort_by { |entry| -entry['snapshot_timestamp'].to_i }
    add_target_grade_transitions!(entries, changed_snapshot)

    tmp_path = "#{path}.tmp"
    Zlib::GzipWriter.open(tmp_path) { |gz| gz.write(JSON.generate(entries)) }
    FileUtils.mv(tmp_path, path)

    meta_path = FileHelper.unit_task_status_snapshot_stats_meta_path(self, create: true)
    File.write("#{meta_path}.tmp", JSON.generate({
      'version' => TASK_COMPLETION_SNAPSHOT_STATS_VERSION,
      'grade_values' => grade_values,
      'teaching_weeks' => snapshot_teaching_weeks,
      'snapshot_timestamps' => entries.map { |entry| entry['snapshot_timestamp'] }.sort
    }))
    FileUtils.mv("#{meta_path}.tmp", meta_path)

    entries
  rescue JSON::ParserError, Zlib::Error
    # An unreadable file cannot be merged into; drop it so the retry does a full rebuild.
    FileUtils.rm_f(path)
    refresh_task_completion_snapshot_stats!(&progress)
  end

  private

  def module_abbreviations_for_csv(module_rows)
    # Older exports only identified the source on the module row, which may have failed to import.
    imported = module_rows.map { |row| row[:abbreviation] }
    placed = task_definitions.where.not(module_task_definition_id: nil).pluck(:abbreviation)
    (imported + placed).to_set { |abbreviation| abbreviation.to_s.strip.downcase }
  end

  # Reject the entire row before committing changes to the task or its existing prerequisites.
  def local_prerequisites_from_csv(definition, row, module_abbreviations)
    return [] if row[:task_prerequisites].blank?

    references = JSON.parse(row[:task_prerequisites])
    references.each do |reference|
      abbreviation = reference.fetch('abbreviation').strip
      next unless reference.key?('module_task_definition_id') || module_abbreviations.include?(abbreviation.downcase)

      raise ArgumentError, "Cannot import #{definition.abbreviation}: module prerequisite #{abbreviation} is not allowed on a regular teaching unit task."
    end
    references
  end

  def snapshot_teaching_weeks
    pauses = teaching_period&.week_pausing_breaks || []
    [start_date.to_i, pauses.map { |pause| [pause.start_date.to_i, pause.number_of_days] }.sort]
  end

  # Entries are newest first. Compare only the last populated capture of each teaching week.
  def add_target_grade_transitions!(entries, changed_snapshot)
    weekly = {}
    entries.each do |entry|
      week = [week_number(Time.zone.at(entry['snapshot_timestamp'].to_i)), 0].max
      if entry['student_count'].positive? && !weekly.key?(week)
        weekly[week] = entry
      else
        entry.delete('target_grade_transitions')
      end
    end

    weekly.values.last&.delete('target_grade_transitions')
    snapshots = task_completion_snapshots.reload.index_by(&:snapshot_timestamp)
    previous_targets = nil
    weekly.to_a.reverse.each_cons(2) do |(from_week, source), (to_week, target)|
      from = source['snapshot_timestamp']
      if target.dig('target_grade_transitions', 'from_timestamp') == from && changed_snapshot&.snapshot_timestamp != from
        previous_targets = nil
        next
      end

      previous_targets ||= snapshots.fetch(from).load_target_grade_students
      current_targets = snapshots.fetch(target['snapshot_timestamp']).load_target_grade_students
      counts = TaskCompletionSnapshot.target_grade_transitions(previous_targets, current_targets)
      target['target_grade_transitions'] = counts.merge('from_timestamp' => from, 'from_week' => from_week, 'to_week' => to_week)
      previous_targets = current_targets
    end
  end

  # Read an uploaded CSV with normalised headers (lowercase, spaces as underscores) for the tutorial imports
  def parse_import_csv(file)
    CSV.parse(read_file_to_str(file),
              headers: true,
              header_converters: [->(hdr) { hdr.to_s.strip.downcase.tr(' ', '_') }],
              converters: [->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }])
  end

  # Find the activity type named in a tutorial streams CSV row, by abbreviation or name.
  # Returns [activity_type_or_nil, nil], or [nil, error_message] when it is not a known activity type.
  def tutorial_stream_csv_activity_type(activity_type_text)
    return [nil, nil] if activity_type_text.nil?

    activity_type = ActivityType.find_by(abbreviation: activity_type_text) || ActivityType.find_by(name: activity_type_text)
    return [activity_type, nil] if activity_type

    [nil, "Unknown activity type '#{activity_type_text}' -- use one of: #{ActivityType.pluck(:abbreviation).sort.join(', ')}"]
  end

  # Returns [:success, message] or [:errors, message]
  def create_tutorial_stream_from_csv(abbreviation, name, activity_type, category)
    return [:errors, "Name and activity type are required to create stream #{abbreviation}."] if name.nil? || activity_type.nil?

    first_stream = !tutorial_streams.exists?
    add_tutorial_stream(name, abbreviation, activity_type, category: category)

    message = "Created stream #{abbreviation}."
    # The first stream in a unit takes all existing tasks (see TutorialStream#handle_associated_task_defs)
    message += " All #{task_definitions.count} tasks were assigned to it as it is the first stream in the unit." if first_stream && task_definitions.exists?
    [:success, message]
  end

  # Returns [:success, message] or [:ignored, message]. Blank cells keep the current value.
  def update_tutorial_stream_from_csv(tutorial_stream, name, activity_type, category)
    tutorial_stream.name = name if name
    tutorial_stream.activity_type = activity_type if activity_type
    tutorial_stream.category = category if category

    return [:ignored, "No changes to stream #{tutorial_stream.abbreviation}."] unless tutorial_stream.changed?

    tutorial_stream.save!
    [:success, "Updated stream #{tutorial_stream.abbreviation}."]
  end

  # Resolve the non-blank lookup and number columns of a tutorials CSV row.
  # Returns [found_values, nil], or [nil, error_message] when a value is not valid for this unit.
  def tutorial_csv_lookups(values)
    found = {}

    if values['tutorial_stream']
      found[:tutorial_stream] = tutorial_streams.find_by(abbreviation: values['tutorial_stream'])
      return [nil, "Tutorial stream '#{values['tutorial_stream']}' not found -- import it with the tutorial streams CSV first."] if found[:tutorial_stream].nil?
    end

    if values['tutor_username']
      # Same rule as Tutorial#assign_tutor: a tutor or convenor of this unit who can tutor
      user = User.find_by(username: values['tutor_username'])
      unit_role = user && unit_roles.find_by(user: user)
      unless unit_role && user.has_tutor_capability? && [Role.tutor, Role.convenor].include?(unit_role.role)
        return [nil, "#{values['tutor_username']} is not a tutor or convenor in this unit."]
      end

      found[:unit_role] = unit_role
    end

    if values['campus']
      found[:campus] = Campus.find_by(abbreviation: values['campus']) || Campus.find_by(name: values['campus'])
      return [nil, "Campus '#{values['campus']}' not found."] if found[:campus].nil?
    end

    { 'duration_minutes' => 1, 'capacity' => -1 }.each do |col, minimum|
      next if values[col].nil?

      number = Integer(values[col], 10, exception: false)
      return [nil, "#{col} must be a whole number of #{minimum} or more (got '#{values[col]}')."] if number.nil? || number < minimum

      found[col.to_sym] = number
    end

    [found, nil]
  end

  # Returns [:success, message] or [:errors, message]
  def create_tutorial_from_csv(values, found)
    abbreviation = values['abbreviation']
    required = %w[tutorial_stream meeting_day meeting_time meeting_location].select { |col| values[col].nil? }
    return [:errors, "#{required.join(', ')} required to create tutorial #{abbreviation}."] if required.any?

    tutor_role = found[:unit_role] || main_convenor
    return [:errors, "No tutor given for #{abbreviation} and the unit has no main convenor."] if tutor_role.nil?

    tutorial = add_tutorial(values['meeting_day'], values['meeting_time'], values['meeting_location'], tutor_role.user,
                            found[:campus], found.fetch(:capacity, -1), abbreviation, found[:tutorial_stream])
    return [:errors, "Unable to create tutorial #{abbreviation} with tutor #{tutor_role.user.username}."] if tutorial.nil?

    tutorial.update!(duration_minutes: found[:duration_minutes]) if found.key?(:duration_minutes)

    message = "Created tutorial #{abbreviation}."
    message += " Tutor set to the main convenor #{tutor_role.user.username}." unless found.key?(:unit_role)
    [:success, message]
  end

  # Returns [:success, message] or [:ignored, message]. Blank cells keep the current value.
  def update_tutorial_from_csv(tutorial, values, found)
    tutorial.tutorial_stream = found[:tutorial_stream] if found.key?(:tutorial_stream)
    tutorial.unit_role = found[:unit_role] if found.key?(:unit_role)
    tutorial.campus = found[:campus] if found.key?(:campus)
    tutorial.capacity = found[:capacity] if found.key?(:capacity)
    tutorial.duration_minutes = found[:duration_minutes] if found.key?(:duration_minutes)
    %w[meeting_day meeting_time meeting_location].each { |col| tutorial[col] = values[col] if values[col] }

    return [:ignored, "No changes to tutorial #{tutorial.abbreviation}."] unless tutorial.changed?

    tutorial.save!
    [:success, "Updated tutorial #{tutorial.abbreviation}."]
  end

  def delete_associated_files
    unit_path = FileHelper.unit_dir(self, create: false)
    unit_portfolio_path = FileHelper.unit_portfolio_dir(self, create: false)
    submission_history_path = FileHelper.unit_submission_history_dir(self)
    jplag_report_path = FileHelper.unit_jplag_report_dir(self, create: false)

    FileUtils.rm_rf unit_path
    FileUtils.rm_rf unit_portfolio_path
    FileUtils.rm_rf submission_history_path
    FileUtils.rm_rf jplag_report_path
  end

  def update_overdue_tasks_aip
    return unless saved_change_to_mark_late_submissions_as_assess_in_portfolio? && mark_late_submissions_as_assess_in_portfolio

    # If the mark_late_submissions_as_assess_in_portfolio was enabled, move all Time & Feedback exceeded tasks to Assess in Portfolio
    overdue_statuses = [TaskStatus.time_exceeded.id]

    tasks.where(task_status_id: overdue_statuses).find_each do |task|
      task.add_status_comment(main_convenor.user, TaskStatus.assess_in_portfolio)
      task.update(task_status_id: TaskStatus.assess_in_portfolio.id)
    end
  end

  def propogate_date_changes_to_tasks
    return unless saved_change_to_start_date?

    # Get the time from the old start date to the new start date.
    # using... new - old ... if moved forward in time new > old
    # so diff is positive and added to each task definition moves task definitions forward
    date_diff = saved_change_to_start_date[1] - saved_change_to_start_date[0]

    task_definitions.each do |td|
      td.propogate_date_changes(date_diff) unless td.inherited_from_program?
    end
  end

  def move_files_on_code_change
    return unless saved_change_to_code?

    old_dir = FileHelper.dir_for_unit_code_and_id(saved_change_to_code[0], id, create: false, archived: archived)
    new_dir = FileHelper.unit_dir(self, create: false)
    if File.exist?(old_dir) && !File.exist?(new_dir)
      FileUtils.mv(old_dir, new_dir)
      update_content_site_archive_paths(old_dir, new_dir)
    end

    old_submission_history_dir = File.join(
      FileHelper.root_submission_history_dir(archived: archived),
      FileHelper.sanitized_path("#{saved_change_to_code[0]}-#{id}")
    )

    if File.exist? old_submission_history_dir
      new_submission_history_dir = FileHelper.unit_submission_history_dir(self)
      FileUtils.mv(old_submission_history_dir, new_submission_history_dir) unless File.exist? new_submission_history_dir
    end

    old_jplag_report_dir = File.join(
      FileHelper.root_jplag_report_dir(archived: archived),
      FileHelper.sanitized_path("#{saved_change_to_code[0]}-#{id}")
    )

    if File.exist? old_jplag_report_dir
      new_jplag_report_dir = FileHelper.unit_jplag_report_dir(self, create: false)
      FileUtils.mv(old_jplag_report_dir, new_jplag_report_dir) unless File.exist? new_jplag_report_dir
    end

    # rubocop:disable Rails/SkipsModelValidations
    tasks.where('portfolio_evidence IS NOT NULL').update_all("portfolio_evidence = REPLACE(portfolio_evidence, '#{saved_change_to_code[0]}-#{id}', '#{code}-#{id}')")
    # rubocop:enable Rails/SkipsModelValidations
  end

  def update_content_site_archive_paths(old_dir, new_dir)
    old_content_dir = File.join(old_dir, 'content_sites')
    new_content_dir = File.join(new_dir, 'content_sites')
    unit_content_sites.find_each do |site|
      next unless File.dirname(site.archive_path) == old_content_dir

      # The archive contents and published URL are unchanged.
      # rubocop:disable Rails/SkipsModelValidations
      site.update_column(:archive_path, File.join(new_content_dir, File.basename(site.archive_path)))
      # rubocop:enable Rails/SkipsModelValidations
    end
  end
  private :update_content_site_archive_paths
end
