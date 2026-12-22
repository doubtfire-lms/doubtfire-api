require 'json'

class TaskDefinition < ApplicationRecord
  include ProgramRecord

  JPLAG_LANGUAGES = %w[
    java c cpp csharp python3 javascript typescript golang kotlin rlang rust swift
    scala llvmir scheme emf emf-model scxml text multi ipynb
  ].freeze

  include ApplicationHelper
  include FileHelper
  include MimeCheckHelpers
  include CsvHelper

  def self.permissions
    convenor_role_permissions = [
      :create_feedback_chips,
      :get_feedback_chips,
      :update,
      :upload_csv,
      :get_los,
      :create_task_prerequisite,
      :get_discussion_prompt,
      :create_discussion_prompt,
      :manage_overseer_steps
    ]

    admin_role_permissions = [
      :create_feedback_chips,
      :get_feedback_chips,
      :update,
      :upload_csv,
      :get_los,
      :create_task_prerequisite,
      :get_discussion_prompt,
      :create_discussion_prompt,
      :manage_overseer_steps
    ]

    tutor_role_permissions = [
      :get_feedback_chips,
      :get_los,
      :get_discussion_prompt,
      :create_discussion_prompt
    ]

    auditor_role_permissions = [
      :get_feedback_chips
    ]

    nil_role_permissions = []

    {
      convenor: convenor_role_permissions,
      admin: admin_role_permissions,
      tutor: tutor_role_permissions,
      auditor: auditor_role_permissions,
      nil: nil_role_permissions
    }
  end

  delegate :role_for, to: :unit

  before_validation :normalize_upload_requirement_keys
  before_destroy :ensure_not_used_as_prerequisite, prepend: true
  before_destroy :preserve_module_tasks, prepend: true
  after_destroy_commit :delete_associated_files, unless: :module_task_definition_id?

  after_update :move_files_on_abbreviation_change, if: :saved_change_to_abbreviation?
  after_update :remove_old_group_submissions, if: :has_removed_group?
  after_update :check_and_update_tii_status, if: :saved_change_to_upload_requirements?
  after_update :update_tii_group, if: :saved_change_to_due_date?
  after_update :update_overdue_tasks_aip, if: :saved_change_to_assess_in_portfolio_only?
  after_update :reset_overdue_tasks, if: :saved_change_to_due_date?

  SHARED_DEFINITION_ATTRIBUTES = %w[
    name description abbreviation upload_requirements restrict_status_updates staff_managed_task
    requires_discussion max_quality_pts assessment_enabled overseer_image_id
    plagiarism_warn_pct similarity_language use_resources_for_jplag_base_code
    lock_assessments_to_tutorial_stream scorm_enabled scorm_allow_review scorm_bypass_test
    scorm_time_delay_enabled scorm_attempt_limit
  ].freeze

  # Model associations
  belongs_to :unit, optional: false # Foreign key
  belongs_to :group_set, optional: true
  belongs_to :tutorial_stream, optional: true
  belongs_to :overseer_image, optional: true
  belongs_to :module_task_definition, class_name: 'TaskDefinition', optional: true, inverse_of: :module_placements

  has_many :module_placements,
           class_name: 'TaskDefinition',
           foreign_key: :module_task_definition_id,
           inverse_of: :module_task_definition,
           dependent: :restrict_with_error

  before_validation :inherit_module_task_definition, if: :module_task_definition
  before_validation :clear_module_teaching_settings, if: :module_source?
  after_update :update_module_placements, if: :module_source?
  after_update :refresh_placement_grade_stats, if: -> { module_task_definition_id? && saved_change_to_target_grade? }

  has_many :tasks, dependent: :destroy # Destroying a task definition will also nuke any instances
  has_many :task_definition_skill_mappings, dependent: :destroy
  has_many :group_submissions, dependent: :destroy # Destroying a task definition will also nuke any group submissions
  has_many :learning_outcomes, as: :context, dependent: :destroy
  has_many :overseer_steps, -> { order(:sort_order) }, inverse_of: :task_definition, dependent: :destroy

  has_many :tii_group_attachments, dependent: :destroy # destroy uploaded files to tii - after the tasks
  has_many :tii_actions, as: :entity, dependent: :destroy

  has_many :task_prerequisites, dependent: :destroy
  has_many :prerequisites, through: :task_prerequisites, source: :prerequisite

  has_many :grade_due_dates,
           class_name: "TaskDefinitionGradeDueDate",
           dependent: :destroy

  has_many :discussion_prompts, dependent: :destroy

  serialize :upload_requirements, coder: JSON

  # Model validations/constraints
  validates :name, allowed_characters: { type: :title }, uniqueness: { scope: :unit_id } # task definition names within a unit must be unique
  validates :abbreviation, uniqueness: { scope: :unit_id } # task definition names within a unit must be unique

  validates :target_grade, numericality: { only_integer: true, greater_than_or_equal_to: 0 }, unless: :module_source?
  validate :target_grade_enabled_for_unit
  validates :max_quality_pts, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 100, message: 'must be between 0 and 100' }

  validate :upload_requirements, :check_upload_requirements_format
  validates :upload_requirements, presence: { message: 'must include a file to allow students to select skills' },
                                  if: :allow_student_skill_selection?
  validate :submission_history_required_for_overseer

  validates :description, length: { maximum: 4095, allow_blank: true }
  # Existing MOSS tasks can still be edited, but new language selections must match the JPlag UI.
  validates :similarity_language, inclusion: { in: JPLAG_LANGUAGES }, allow_nil: true, if: :will_save_change_to_similarity_language?

  validate :ensure_no_submissions, if: :will_save_change_to_group_set_id?
  validate :unit_must_be_same
  validate :tutorial_stream_present?

  validates :weighting, :start_date, :target_date, presence: true, unless: :module_source?
  validate :valid_module_task_source, if: :module_task_definition_id
  validates :assess_in_portfolio_only, inclusion: { in: [false], message: 'cannot be enabled for learning module tasks' },
                                       if: :module_task?

  validate :check_existing_prerequisites, unless: :module_source?

  validate :cant_disable_aip_only_if_aip_tasks_exist
  validate :cant_enable_aip_only_if_required_complete

  include TaskDefinitionTiiModule
  include TaskDefinitionSimilarityModule

  def module_source?
    unit&.learning_module?
  end

  def module_task?
    module_task_definition_id? || module_source?
  end

  def valid_module_task_source
    return if !module_source? && module_task_definition&.module_source? && module_task_definition.module_task_definition_id.nil?

    errors.add(:module_task_definition, 'must be a task from a learning module')
  end

  def clear_module_teaching_settings
    self.start_date = self.target_date = self.due_date = self.submission_opens_on = nil
    self.group_set = self.tutorial_stream = nil
    self.target_grade = nil
    self.weighting = nil
    self.is_graded = false
    self.allow_student_skill_selection = false
  end

  def update_module_placements
    return unless saved_changes.keys.intersect?(SHARED_DEFINITION_ATTRIBUTES)

    module_placements.find_each(&:save!)
  end

  def refresh_placement_grade_stats
    low, high = saved_change_to_target_grade.minmax
    ActiveRecord.after_all_transactions_commit { RefreshUnitProjectTaskStatsJob.perform_async(unit_id, (low...high).to_a) }
  end

  def effective_overseer_steps
    (module_task_definition || self).overseer_steps
  end

  def effective_discussion_prompts
    (module_task_definition || self).discussion_prompts
  end

  def effective_skill_mappings
    (module_task_definition || self).task_definition_skill_mappings
  end

  def inherit_module_task_definition
    self.attributes = module_task_definition.attributes.slice(*SHARED_DEFINITION_ATTRIBUTES)
    self.group_set = nil
    self.allow_student_skill_selection = false if will_save_change_to_upload_requirements? && upload_requirements.blank?
  end

  def student_skill_selection_enabled?
    allow_student_skill_selection? && !module_source? && upload_requirements.present? && group_set_id.nil? && !staff_managed_task?
  end

  def grade_due_date_overrides
    grade_due_dates.map do |override|
      {
        target_grade: override.target_grade,
        target_due_date: override.target_due_date,
        start_date: override.start_date
      }
    end
  end

  def content_link
    return module_task_definition.content_link if module_task_definition

    return @content_link if defined?(@content_link)

    @content_link = unit.unit_content_links.find do |link|
      link.context_type == 'task_definition' && link.context_key == abbreviation
    end || unit.unit_content_links.find_by(context_type: 'task_definition', context_key: abbreviation)
  end

  def has_content_link?
    content_link.present?
  end

  def task_resource_link
    return module_task_definition.task_resource_link if module_task_definition

    return @task_resource_link if defined?(@task_resource_link)

    @task_resource_link = unit.unit_content_links.find do |link|
      link.context_type == 'task_definition_resource' && link.context_key == abbreviation
    end || unit.unit_content_links.find_by(
      context_type: 'task_definition_resource',
      context_key: abbreviation
    )
  end

  def use_loaded_content_links(content_link:, task_resource_link:)
    @content_link = content_link
    @task_resource_link = task_resource_link
  end

  def has_task_resource_link?
    task_resource_link.present? && task_resource_link.unit_content_site.file?(task_resource_link.route)
  end

  def grade_target_date(target_grade)
    grade_due_dates.find { |g| g.target_grade == target_grade.to_i }&.target_due_date
  end

  def grade_start_date(target_grade)
    grade_due_dates.find { |g| g.target_grade == target_grade.to_i }&.start_date
  end

  def unit_must_be_same
    if unit.present? and tutorial_stream.present? and not unit.eql? tutorial_stream.unit
      errors.add(:unit, "should be same as the unit in the associated tutorial stream")
    end
  end

  def tutorial_stream_present?
    return if module_source?

    if tutorial_stream.nil? and unit.tutorial_streams.exists?
      errors.add(:tutorial_stream, "must be one of the tutorial streams in the unit")
    end
  end

  def cant_disable_aip_only_if_aip_tasks_exist
    return unless will_save_change_to_assess_in_portfolio_only?
    return if assess_in_portfolio_only? # only care about disabling

    if tasks.where(task_status_id: TaskStatus.assess_in_portfolio.id).exists?
      errors.add(:assess_in_portfolio_only, "cannot be disabled while tasks are in the Assess in Portfolio state")
    end
  end

  def cant_enable_aip_only_if_required_complete
    return unless will_save_change_to_assess_in_portfolio_only? && assess_in_portfolio_only?

    dependent = TaskPrerequisite.joins(:task_definition).find_by(prerequisite_id: id, task_status_id: TaskStatus.complete.id)
    return unless dependent

    errors.add(:assess_in_portfolio_only, "cannot be enabled while #{dependent.task_definition.abbreviation} requires this task to be complete")
  end

  def check_existing_prerequisites
    prereqs = TaskPrerequisite.where(task_definition_id: id)
    prereqs.each do |dp|
      next if dp.prerequisite.nil? || dp.module_placement_prerequisite?

      if target_grade < dp.prerequisite.target_grade
        errors.add(:target_grade, "cannot be lower than prerequisite #{dp.prerequisite.abbreviation}'s target grade")
      end
    end

    dependents = TaskPrerequisite.where(prerequisite_id: id)
    dependents.each do |pr|
      next if pr.task_definition.nil? || pr.module_placement_prerequisite?

      if target_grade > pr.task_definition.target_grade
        errors.add(:target_grade, "cannot exceed the target grade #{pr.task_definition.abbreviation} because this is a prerequisite")
      end
    end
  end

  def preserve_module_tasks
    return unless module_source? && tasks.exists?

    errors.add(:base, 'Cannot delete a learning module task with shared progress')
    throw :abort
  end

  def ensure_not_used_as_prerequisite
    return if destroyed_by_association&.name == :task_definitions
    return unless TaskPrerequisite.exists?(prerequisite_id: id)

    errors.add(:base, "Cannot delete task definition while it is used as a prerequisite. Remove the prerequisite links first.")
    throw :abort
  end

  def module_work_pending?
    placements = tasks.where.not(module_task_id: nil)
    processing = placements.includes(:module_task).find_each.any? do |task|
      task.processing_pdf? || SubmissionHistory.pending?(task)
    end

    processing || OverseerAssessment.pre_queued.where(task_id: placements.select(:module_task_id)).exists?
  end

  # Rollover copies the teaching settings while the module continues to own the content.
  def copy_to(other_unit)
    if module_task_definition_id?
      new_td = other_unit.task_definitions.build(
        module_task_definition_id: module_task_definition_id,
        target_grade: target_grade,
        weighting: weighting,
        allow_student_skill_selection: allow_student_skill_selection,
        submission_opens_on: date_in_unit(submission_opens_on&.in_time_zone, other_unit)
      )
    else
      new_td = dup
      new_td.unit = other_unit
      other_unit.task_definitions << new_td
    end

    # Change tutorial stream
    new_td.tutorial_stream = other_unit.tutorial_streams.find_by(abbreviation: tutorial_stream.abbreviation) unless tutorial_stream.nil?

    # change group set
    if is_group_task?
      # Find based upon the group set in the new unit
      new_td.group_set = other_unit.group_sets.find_by(name: self.group_set.name)
    end

    # Adjust dates
    new_td.start_week_and_day = start_week, start_day
    new_td.target_week_and_day = target_week, target_day

    if self['due_date'].present?
      new_td.due_week_and_day = due_week, due_day
    end

    unless module_task_definition_id?
      # Unit-owned files are copied; module-owned files are already shared.
      FileHelper.task_file_dir_for_unit(other_unit, create: true)

      if has_task_sheet?
        destination = new_td.task_sheet()
        FileUtils.cp(task_sheet, destination)
        FileUtils.chmod(0o644, destination)
      end

      if has_uploaded_task_resources?
        # Copy the task resources, and trigger tii integration if needed
        new_td.add_task_resources(task_resources, copy: true)
      end

      if has_scorm_data?
        new_td.add_scorm_data(task_scorm_data, copy: true)
      end
    end

    new_td.save!
    unless module_task_definition_id?
      active_mappings = task_definition_skill_mappings.joins(skill: :skill_framework)
                                                      .where(skills: { archived: false }, skill_frameworks: { archived: false })
      active_mappings.find_each do |mapping|
        new_td.task_definition_skill_mappings.create!(skill: mapping.skill, skill_level: mapping.skill_level)
      end

      overseer_steps.find_each do |step|
        new_td.overseer_steps.create!(
          step.attributes.except('id', 'task_definition_id', 'created_at', 'updated_at')
        )
      end
    end

    grade_due_dates.each do |override|
      new_td.grade_due_dates.create!(
        target_grade: override.target_grade,
        start_date: date_in_unit(override.start_date, other_unit),
        target_due_date: date_in_unit(override.target_due_date, other_unit)
      )
    end

    new_td
  end

  # Map a date to the same week and day in another unit
  def date_in_unit(date, other_unit)
    return nil if date.nil?

    other_unit.date_for_week_and_day(unit.week_number(date), Date::ABBR_DAYNAMES[date.wday])
  end

  def has_removed_group?
    saved_change_to_group_set_id? && group_set_id.nil?
  end

  def ensure_no_submissions
    if tasks.where("submission_date IS NOT NULL").count() > 0
      errors.add(:group_set, "Unable to change group status of task as submissions exist")
    end
  end

  def remove_old_group_submissions
    if group_set_id.nil? && group_submissions.count > 0
      group_submissions.destroy_all
    end
  end

  def detailed_name
    "#{abbreviation} #{name}"
  end

  def update_overdue_tasks_aip
    return unless saved_change_to_assess_in_portfolio_only? && assess_in_portfolio_only?

    overdue_statuses = [TaskStatus.time_exceeded.id]

    tasks.where(task_status_id: overdue_statuses).find_each do |task|
      task.add_status_comment(unit.main_convenor.user, TaskStatus.assess_in_portfolio)
      task.update(task_status_id: TaskStatus.assess_in_portfolio.id)
    end
  end

  def reset_overdue_tasks
    original_due_date = saved_change_to_due_date&.first
    return unless original_due_date
    return if assess_in_portfolio_only

    late_submissions = tasks
                       .where('submission_date > ?', original_due_date)
                       .where(task_status: [TaskStatus.time_exceeded, TaskStatus.assess_in_portfolio])

    late_submissions.each do |task|
      task.add_status_comment(unit.main_convenor.user, TaskStatus.ready_for_feedback)
      task.update(task_status_id: TaskStatus.ready_for_feedback.id)
    end
  end

  def move_files_on_abbreviation_change
    old_abbr, new_abbr = saved_change_to_abbreviation
    unit.unit_content_links
        .where(context_type: %w[task_definition task_definition_resource], context_key: old_abbr)
        .find_each { |link| link.update!(context_key: new_abbr) }
    return if module_task_definition_id?

    ActiveRecord.after_all_transactions_commit do
      definition_file_paths(old_abbr).zip(definition_file_paths(new_abbr)).each do |from, to|
        FileUtils.mv(from, to) if from != to && File.file?(from)
      end
      tasks.find_each { |task| task.move_files_on_abbreviation_change(old_abbr, new_abbr) }
    end
  end

  def docker_image_name_tag
    return nil if overseer_image.nil?

    overseer_image.tag
  end

  def glob_for_upload_requirement(idx)
    "#{idx.to_s.rjust(3, '0')}-#{upload_requirements[idx]['type']}.*"
  end

  def self.valid_upload_requirement_filename?(name)
    return false unless name.is_a?(String) && name.ascii_only?

    name.match?(/\A[a-zA-Z0-9_\- .]+\z/) && !['', '.', '..'].include?(name.strip)
  end

  # Validate the format of the upload requirements
  def check_upload_requirements_format
    json_data = self.upload_requirements
    return if json_data.nil?

    # ensure we have a structure that is : [ { "key": "...", "name": "...", "type": "...", "tii_check": "...", "tii_pct": "..."}, { ... } ]
    unless json_data.class == Array
      errors.add(:upload_requirements, 'is not in a valid format! Should be [ { "key": "...", "name": "...", "type": "...", "tii_check": "...", "tii_pct": "..."}, { ... } ]. Did not contain array.')
      return
    end

    # Checking each upload requirement - i used to index files and for user errors
    i = 0
    for req in json_data do
      # Each requirement is a json object
      unless req.class == Hash
        errors.add(:upload_requirements, "is not in a valid format! Should be [ { \"key\": \"...\", \"name\": \"...\", \"type\": \"...\", \"tii_check\": \"...\", \"tii_pct\": \"...\"}, { ... } ]. Array did not contain hashes for item #{i + 1}..")
        return
      end

      # Check we have the keys we need
      if (!req.key? 'key') || (!req.key? 'name') || (!req.key? 'type')
        errors.add(:upload_requirements, "is not in a valid format! Must contain [ { \"key\": \"...\", \"name\": \"...\", \"type\": \"...\"}, { ... } ]. Missing a key for item #{i + 1}.")
        return
      end

      req['type'] = 'zip' if req['type'] == 'archive'

      # Check keys only contain supported upload requirement settings
      unless req.keys.excluding('key', 'type', 'name', 'tii_check', 'tii_pct', 'submission_history').empty?
        errors.add(:upload_requirements, "has additional values for item #{i + 1} --> #{req.keys.join(' ')}.")
      end

      # Check the name matches a valid filename format
      unless self.class.valid_upload_requirement_filename?(req['name'])
        errors.add(:upload_requirements, "the name for item #{i + 1} does not seem to be a valid filename --> #{req['name']}.")
      end

      # Check the type is either document, image, code, or zip
      unless %w(document image code zip).include? req['type']
        errors.add(:upload_requirements, "the type for item #{i + 1} is not valid --> #{req['type']}.")
      end

      # Check that tii check is a boolean
      unless req['tii_check'].blank? || [true, false].include?(req['tii_check'])
        errors.add(:upload_requirements, "the tii_check for item #{i + 1} is not a boolean --> #{req['tii_check']}.")
      end

      # Check that tii_pct is a non-negative number
      unless req['tii_pct'].blank? || (req['tii_pct'].is_a?(Numeric) && req['tii_pct'] >= 0)
        errors.add(:upload_requirements, "the tii_pct for item #{i + 1} is not a non-negative number --> #{req['tii_pct']}.")
      end

      unless req['submission_history'].blank? || [true, false].include?(req['submission_history'])
        errors.add(:upload_requirements, "the submission_history for item #{i + 1} is not a boolean --> #{req['submission_history']}.")
      end

      i += 1
    end
  end

  def normalize_upload_requirement_keys
    return unless upload_requirements.is_a?(Array)
    return unless upload_requirements.all? { |requirement| requirement.is_a?(Hash) && requirement.key?('key') }

    normalized_requirements = self.class.normalize_upload_requirement_keys(upload_requirements)
    self.upload_requirements = normalized_requirements unless normalized_requirements == upload_requirements
  end

  def submission_history_required_for_overseer
    return unless assessment_enabled?
    return if upload_requirements&.any? { |requirement| requirement['submission_history'] == true }

    errors.add(:upload_requirements, 'must include at least one file in submission history when Overseer is enabled')
  end

  def number_of_uploaded_files
    upload_requirements.length
  end

  def number_of_documents
    upload_requirements.map{|req| req['type'] == 'document' ? 1 : 0}.inject(:+) || 0
  end

  # Returns true if the uploaded file is a document
  def is_document?(idx)
    return false unless idx >= 0 && idx < upload_requirements.length
    upload_requirements[idx]['type'] == 'document'
  end

  # Return the type for the upload at the given index
  # @param idx the index of the upload requirement
  def type_for_upload(idx)
    return nil unless idx >= 0 && idx < upload_requirements.length
    upload_requirements[idx]['type']
  end

  def self.to_csv(unit, task_definitions)
    grade_columns = grade_override_csv_columns(unit)
    columns = csv_columns
    columns.insert(columns.index(:due_day) + 1, *grade_columns)

    CSV.generate do |csv|
      csv << columns
      task_definitions.each do |task_definition|
        values = task_definition.csv_values.merge(grade_columns.zip(task_definition.grade_override_csv_values).to_h)
        csv << values.values_at(*columns)
      end
    end
  end

  # Pass uses the task's own dates, so only higher grades have overrides
  def self.override_grades(unit)
    unit.grade_values.reject(&:zero?)
  end

  # Keyed by abbreviation (eg. grade_hd_target_week) so columns are readable
  def self.grade_csv_key(unit, grade)
    unit.grade_abbreviation(grade).downcase.tr(' ', '_')
  end

  def self.grade_override_csv_columns(unit)
    override_grades(unit).flat_map do |grade|
      key = grade_csv_key(unit, grade)
      %w(start_week start_day target_week target_day).map { |col| :"grade_#{key}_#{col}" }
    end
  end

  def grade_override_csv_values
    TaskDefinition.override_grades(unit).flat_map do |grade|
      override = grade_due_dates.find { |g| g.target_grade == grade }
      [override&.start_date, override&.target_due_date].flat_map do |date|
        # '-' rather than blank so Excel doesn't overflow the previous cell into it
        date.nil? ? %w(- -) : [unit.week_number(date), Date::ABBR_DAYNAMES[date.wday]]
      end
    end
  end

  # Export the learning outcomes for this task definition to a CSV file
  # @param _include_tlos [Boolean] ignored as at the task definition level already
  def export_learning_outcome_to_csv(*)
    CSV.generate do |row|
      row << LearningOutcome.csv_header
      learning_outcomes.each do |outcome|
        outcome.add_csv_row row
      end
    end
  end

  def export_feedback_chips_to_csv(*)
    CSV.generate do |row|
      row << Feedback::FeedbackChip.csv_header
      learning_outcomes.each do |outcome|
        outcome.feedback_chips.each do |chip|
          chip.add_csv_row row
        end
      end
    end
  end

  def export_title
    abbreviation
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
              header_converters: [->(i) { i.nil? ? '' : i }, :downcase, ->(hdr) { hdr&.strip }],
              converters: [->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }]).each do |row|
      # Make sure we're not looking at the header or an empty line
      next if row[0] =~ /abbreviation/

      begin
        LearningOutcome.create_from_csv(unit, self, row, result)
      rescue StandardError => e
        result[:errors] << { row: row, message: e.message.to_s }
      end
    end

    result
  end

  def start_week
    unit.week_number(start_date)
  end

  def start_day
    Date::ABBR_DAYNAMES[start_date.wday] if start_date
  end

  def start_week_and_day= value
    week, day = value
    self.start_date = unit.date_for_week_and_day(week, day)
  end

  def target_week
    unit.week_number(target_date)
  end

  def target_day
    Date::ABBR_DAYNAMES[target_date.wday] if target_date
  end

  def target_week_and_day= value
    week, day = value
    self.target_date = unit.date_for_week_and_day(week, day)
  end

  # Override due date to return either the final date of the unit, or the set due date
  def due_date
    return self['due_date'] if self['due_date'].present?

    return unit.end_date # TODO: use nil as default to improve performance
  end

  def due_week
    if due_date.present?
      unit.week_number(due_date)
    else
      ''
    end
  end

  def due_week_and_day= value
    week, day = value
    self.due_date = unit.date_for_week_and_day(week, day)
  end

  def due_day
    if due_date
      Date::ABBR_DAYNAMES[due_date.wday]
    else
      ''
    end
  end

  # Update all task dates by date_diff
  def propogate_date_changes date_diff
    self.start_date += date_diff
    self.target_date += date_diff
    self.due_date += date_diff unless self.due_date.nil?
    # The shift is in seconds, while submission_opens_on stores a calendar date.
    self.submission_opens_on = (submission_opens_on.in_time_zone + date_diff).to_date if submission_opens_on
    self.save!

    grade_due_dates.each do |override|
      override.update!(
        start_date: override.start_date&.+(date_diff),
        target_due_date: override.target_due_date&.+(date_diff)
      )
    end
  end

  def csv_values
    source = module_source? ? self : module_task_definition
    attributes.symbolize_keys.merge(
      module_unit_id: source&.unit_id,
      module_task_definition_id: module_task_definition_id || source&.id,
      group_set: group_set&.name.to_s,
      upload_requirements: upload_requirements.to_json,
      start_week: start_week, start_day: start_day,
      target_week: target_week, target_day: target_day,
      due_week: due_week, due_day: due_day,
      submission_opens_week: unit.week_number(submission_opens_on&.in_time_zone),
      submission_opens_day: submission_opens_on&.strftime('%a'),
      tutorial_stream: tutorial_stream&.abbreviation,
      task_prerequisites: task_prerequisites.map do |requirement|
        prerequisite = requirement.prerequisite
        source_id = prerequisite.module_source? ? prerequisite.id : prerequisite.module_task_definition_id
        { abbreviation: prerequisite.abbreviation, task_status_id: requirement.task_status_id, module_task_definition_id: source_id }.compact
      end.to_json,
      discussion_prompts: effective_discussion_prompts.map { |prompt| prompt.slice(:content, :priority) }.to_json,
      overseer_steps: overseer_steps_csv_value
    )
  end

  def overseer_steps_csv_value
    effective_overseer_steps.map do |step|
      {
        name: step.name,
        description: step.description,
        display_name: step.display_name,
        display_description: step.display_description,
        run_command: step.run_command,
        timeout: step.timeout,
        sort_order: step.sort_order,
        step_type: step.step_type,
        partial_output_diff: step.partial_output_diff,
        stdin_input_file: step.stdin_input_file,
        expected_output_file: step.expected_output_file,
        feedback_message: step.feedback_message,
        status_on_success: TaskStatus.find_by(id: step.status_on_success_id)&.status_key,
        status_on_failure: TaskStatus.find_by(id: step.status_on_failure_id)&.status_key,
        halt_on_success: step.halt_on_success,
        halt_on_failure: step.halt_on_failure,
        show_expected_output: step.show_expected_output,
        show_stdin: step.show_stdin,
        show_stdout: step.show_stdout,
        enabled: step.enabled
      }
    end.to_json
  end

  def self.csv_columns
    [:name, :abbreviation, :module_unit_id, :module_task_definition_id, :description, :weighting, :target_grade, :restrict_status_updates,
     :staff_managed_task, :requires_discussion, :lock_assessments_to_tutorial_stream, :max_quality_pts,
     :is_graded, :plagiarism_warn_pct, :scorm_enabled, :scorm_allow_review, :scorm_bypass_test, :scorm_time_delay_enabled,
     :scorm_attempt_limit, :group_set, :upload_requirements, :start_week, :start_day, :target_week, :target_day,
     :due_week, :due_day, :submission_opens_week, :submission_opens_day, :tutorial_stream, :allow_student_skill_selection,
     :assess_in_portfolio_only, :task_prerequisites, :discussion_prompts, :overseer_steps]
  end

  def self.required_csv_columns
    csv_columns - %i[module_unit_id module_task_definition_id submission_opens_week submission_opens_day allow_student_skill_selection overseer_steps]
  end

  def self.csv_boolean(value)
    %w(Yes y Y yes true TRUE 1).include? value.to_s.strip
  end

  def self.teaching_settings_for_csv_row(unit, row)
    settings = {
      target_grade: row[:target_grade].to_i,
      weighting: row[:weighting].to_i,
      assess_in_portfolio_only: csv_boolean(row[:assess_in_portfolio_only]),
      due_date: unit.date_for_week_and_day(row[:due_week].to_i, row[:due_day].to_s.strip)
    }
    %i[start target].each do |key|
      date = unit.date_for_week_and_day(row[:"#{key}_week"].to_i, row[:"#{key}_day"].to_s.strip)
      return [nil, "Unable to determine #{key} date -- need week number and day, e.g. 'Wed'"] unless date

      settings[:"#{key}_date"] = date
    end

    if row.header?(:submission_opens_week) || row.header?(:submission_opens_day)
      week = row[:submission_opens_week].to_s.strip
      day = row[:submission_opens_day].to_s.strip
      unless week.empty? && day.empty?
        opens_on = unit.date_for_week_and_day(week.to_i, day) if week.match?(/\A-?\d+\z/)
        return [nil, 'Unable to determine submission opening date'] unless opens_on
      end
      settings[:submission_opens_on] = opens_on
    end
    settings[:allow_student_skill_selection] = csv_boolean(row[:allow_student_skill_selection]) if row.header?(:allow_student_skill_selection)

    if row[:tutorial_stream].present?
      stream = unit.tutorial_streams.find_by('abbreviation = :name OR name = :name', name: row[:tutorial_stream].strip)
      return [nil, "Unknown tutorial stream '#{row[:tutorial_stream]}'"] if stream.nil? && unit.tutorial_streams.exists?

      settings[:tutorial_stream] = stream
    end
    [settings, nil]
  end

  def self.task_def_for_csv_row(unit, row)
    return [nil, false, 'A learning module cannot import tasks.'] if unit.learning_module?
    return [nil, false, 'Abbreviation and name cannot be empty.'] if row[:abbreviation].blank? || row[:name].blank?

    abbreviation = row[:abbreviation].strip
    name = row[:name].strip
    if row[:module_task_definition_id].present? || row[:module_unit_id].present?
      source_id = row[:module_task_definition_id].to_s.strip
      source = find_by(id: source_id) if source_id.match?(/\A[1-9]\d*\z/)
      unless source&.module_source? && (row[:module_unit_id].blank? || source.unit_id.to_s == row[:module_unit_id].strip)
        return [nil, false, "Invalid learning module or source task definition for #{abbreviation}."]
      end

      # A CSV exported directly from a module has no teaching dates or grading settings.
      if %i[start_week start_day target_week target_day target_grade weighting].all? { |column| row[column].blank? }
        placement = ModuleTaskPlacement.add!(unit: unit, definition: source, settings: ModuleTaskPlacement.default_settings(unit))
        return [placement, placement.previously_new_record?, "Linked module task #{placement.abbreviation}."]
      end
    else
      # Older CSVs can update a placement already in this unit. Only an explicit source ID can create one.
      result = unit.task_definitions.find_by(abbreviation: abbreviation) || unit.task_definitions.find_by(name: name)
      source = result&.module_task_definition
      return [nil, false, "Missing module source for #{abbreviation}."] if result&.module_task_definition_id && !source
    end

    settings, settings_error = teaching_settings_for_csv_row(unit, row)
    return [nil, false, "#{settings_error} for #{abbreviation}"] if settings_error
    grade_overrides, override_error = grade_overrides_for_csv_row(unit, row)
    return [nil, false, "#{override_error} for #{abbreviation}"] if override_error
    return import_module_placement_from_csv(unit, source, settings, grade_overrides) if source

    new_task = result.nil?
    result&.task_prerequisites&.destroy_all

    if new_task
      # Remember creation triggers project task updates... so need correct weight
      result = TaskDefinition.find_or_create_by(unit_id: unit.id, tutorial_stream: settings[:tutorial_stream], name: name, abbreviation: abbreviation) do |td|
        td.assign_attributes(settings.slice(:target_date, :start_date, :weighting))
      end
    end

    result.assign_attributes(settings)
    result.name                        = name
    result.unit_id                     = unit.id
    result.abbreviation                = abbreviation
    result.description                 = "#{row[:description]}".strip
    result.restrict_status_updates     = csv_boolean(row[:restrict_status_updates])
    result.staff_managed_task          = csv_boolean(row[:staff_managed_task])
    result.requires_discussion         = csv_boolean(row[:requires_discussion])
    result.lock_assessments_to_tutorial_stream = csv_boolean(row[:lock_assessments_to_tutorial_stream])
    result.max_quality_pts             = row[:max_quality_pts].to_i
    result.is_graded                   = csv_boolean(row[:is_graded])
    unless row[:upload_requirements].nil?
      upload_requirements = JSON.parse(row[:upload_requirements])
      result.upload_requirements = normalize_upload_requirement_keys(upload_requirements)
    end

    result.scorm_enabled               = csv_boolean(row[:scorm_enabled])
    result.scorm_allow_review          = csv_boolean(row[:scorm_allow_review])
    result.scorm_bypass_test           = csv_boolean(row[:scorm_bypass_test])
    result.scorm_time_delay_enabled    = csv_boolean(row[:scorm_time_delay_enabled])
    result.scorm_attempt_limit         = row[:scorm_attempt_limit].to_i

    result.plagiarism_warn_pct         = row[:plagiarism_warn_pct].to_i

    if row[:group_set].present?
      result.group_set = unit.group_sets.where(name: row[:group_set]).first
    end

    import_discussion_prompts_from_csv_row(result, row)
    import_overseer_steps_from_csv_row(result, row)

    if result.valid? && (row[:group_set].blank? || result.group_set.present?)
      begin
        result.save
      rescue
        result.destroy
        return [nil, false, 'Failed to save definition due to data error.']
      end
    else
      # delete the task if it was new
      result.destroy if new_task
      if result.group_set.nil? && row[:group_set].present?
        return [nil, false, "Unable to find groupset with name #{row[:group_set]} in unit."]
      else
        return [nil, false, result.errors.full_messages.join('. ')]
      end
    end

    result.apply_grade_overrides(grade_overrides)

    [result, new_task, new_task ? "Added new task definition #{result.abbreviation}." : "Updated existing task #{result.abbreviation}"]
  end

  def self.import_module_placement_from_csv(unit, source, settings, grade_overrides)
    transaction(requires_new: true) do
      placement = ModuleTaskPlacement.add!(unit: unit, definition: source, settings: settings)
      added = placement.previously_new_record?
      # A dependent row may have already created this prerequisite with its own dates.
      placement.update!(settings) unless added
      placement.apply_grade_overrides(grade_overrides)
      [placement, added, "#{added ? 'Added' : 'Updated'} module task #{placement.abbreviation}."]
    end
  end

  def apply_grade_overrides(grade_overrides)
    grade_overrides.each do |grade, dates|
      override = grade_due_dates.find_or_initialize_by(target_grade: grade)
      if dates.empty?
        override.destroy if override.persisted?
      else
        override.update!(start_date: dates[:start_date], target_due_date: dates[:target_due_date])
      end
    end
  end

  # Reads grade_<n>_(start|target)_(week|day) columns into { grade => { start_date:, target_due_date: } }.
  # Grades whose columns are all blank (or '-') map to {} so existing overrides are cleared.
  def self.grade_overrides_for_csv_row(unit, row)
    grades_by_key = override_grades(unit).index_by { |grade| grade_csv_key(unit, grade) }
    grade_keys = row.headers.filter_map { |hdr| hdr.to_s[/\Agrade_(.+)_(?:start|target)_(?:week|day)\z/, 1] }.uniq

    overrides = {}
    grade_keys.each do |grade_key|
      dates = {}
      { start_date: 'start', target_due_date: 'target' }.each do |key, prefix|
        week, day = %w(week day).map { |part| row[:"grade_#{grade_key}_#{prefix}_#{part}"].to_s.strip.sub(/\A-\z/, '') }
        next if week.empty? && day.empty?

        date = unit.date_for_week_and_day(week.to_i, day) unless week.empty? || day.empty?
        return [nil, "Unable to determine grade #{grade_key.upcase} #{prefix} date -- need week number, and day short text eg. 'Wed'"] if date.nil?

        dates[key] = date
      end

      grade = grades_by_key[grade_key]
      if grade.nil?
        return [nil, "Grade #{grade_key.upcase} cannot have date overrides in this unit"] if dates.any?

        next
      end

      overrides[grade] = dates
    end

    [overrides, nil]
  end

  def self.normalize_upload_requirement_keys(upload_requirements)
    return upload_requirements unless upload_requirements.is_a?(Array)

    upload_requirements.map.with_index do |requirement, idx|
      next requirement unless requirement.is_a?(Hash)

      requirement.merge('key' => "file#{idx}")
    end
  end

  def self.import_discussion_prompts_from_csv_row(task_definition, row)
    task_definition.discussion_prompts.destroy_all
    return if row[:discussion_prompts].blank?

    prompts = JSON.parse(row[:discussion_prompts])
    prompts.each do |prompt|
      DiscussionPrompt.create!({
                                 task_definition: task_definition,
                                 content: prompt['content'],
                                 priority: prompt['priority']
                               })
    end
  end

  def self.import_overseer_steps_from_csv_row(task_definition, row)
    task_definition.overseer_steps.destroy_all
    return if row[:overseer_steps].blank?

    JSON.parse(row[:overseer_steps]).each do |step|
      OverseerStep.create!(
        task_definition: task_definition,
        name: step['name'],
        description: step['description'],
        display_name: step['display_name'],
        display_description: step['display_description'],
        run_command: step['run_command'],
        timeout: step['timeout'],
        sort_order: step['sort_order'],
        step_type: step['step_type'],
        partial_output_diff: step['partial_output_diff'],
        stdin_input_file: step['stdin_input_file'],
        expected_output_file: step['expected_output_file'],
        feedback_message: step['feedback_message'],
        status_on_success_id: status_id_from_csv(step['status_on_success']),
        status_on_failure_id: status_id_from_csv(step['status_on_failure']),
        halt_on_success: step['halt_on_success'],
        halt_on_failure: step['halt_on_failure'],
        show_expected_output: step['show_expected_output'],
        show_stdin: step['show_stdin'],
        show_stdout: step['show_stdout'],
        enabled: step.key?('enabled') ? step['enabled'] : true
      )
    end
  end

  def self.status_id_from_csv(value)
    return nil if value.blank?

    TaskStatus.status_for_name(value)&.id || TaskStatus.find_by(id: value.to_i)&.id
  end

  def is_group_task?
    !group_set.nil?
  end

  def has_task_resources?
    has_task_resource_link? || has_uploaded_task_resources?
  end

  def has_uploaded_task_resources?
    File.exist? task_resources(false)
  end

  def has_task_assessment_resources?
    File.exist? task_assessment_resources(false)
  end

  def has_task_assessment_script?
    File.exist? task_assessment_script(false)
  end

  def has_task_sheet?
    File.exist? task_sheet(false)
  end

  def has_scorm_data?
    File.exist? task_scorm_data
  end

  def scorm_enabled?
    scorm_enabled
  end

  def scorm_allow_review?
    scorm_allow_review
  end

  def scorm_bypass_test?
    scorm_bypass_test
  end

  def scorm_time_delay_enabled?
    scorm_time_delay_enabled
  end

  def scorm_attempt_limit?
    scorm_attempt_limit
  end

  def has_jplag_report?
    File.exist? jplag_report
  end

  def is_graded?
    is_graded
  end

  def has_stars?
    max_quality_pts > 0
  end

  def add_task_sheet(file)
    reject_program_change! if inherited_from_program?
    destination = task_sheet
    FileUtils.mv file, destination
    # Uploaded tempfiles can be 0600; the file server reads this from a separate host.
    FileUtils.chmod(0o644, destination)
    ProgramTaskFiles.publish!(self)
  end

  def remove_task_sheet()
    reject_program_change! if inherited_from_program?
    if has_task_sheet?
      FileUtils.rm task_sheet
    end
    ProgramTaskFiles.publish!(self)
  end

  # Move task resources into place
  def add_task_resources(file, copy: false)
    reject_program_change! if inherited_from_program?
    destination = task_resources
    if copy
      FileUtils.cp file, destination
    else
      FileUtils.mv file, destination
    end
    FileUtils.chmod(0o644, destination)

    # If TII is enabled, then we need to great group attachments
    if tii_checks?
      send_group_attachments_to_tii
    end
    ProgramTaskFiles.publish!(self)
  end

  def remove_task_resources()
    reject_program_change! if inherited_from_program?
    if has_uploaded_task_resources?
      FileUtils.rm task_resources

      tii_group_attachments.destroy_all if tii_checks? && !has_task_resource_link?
    end
    ProgramTaskFiles.publish!(self)
  end

  def add_task_assessment_resources(file)
    reject_program_change! if inherited_from_program?
    FileUtils.mv file, task_assessment_resources
    # TODO: Use FACL instead in future.
    `chmod 755 #{task_assessment_resources}`
    ProgramTaskFiles.publish!(self)
  end

  def remove_task_assessment_resources()
    reject_program_change! if inherited_from_program?
    if has_task_assessment_resources?
      FileUtils.rm task_assessment_resources
    end
    ProgramTaskFiles.publish!(self)
  end

  def add_scorm_data(file, copy: false)
    reject_program_change! if inherited_from_program?
    destination = task_scorm_data
    if copy
      FileUtils.cp file, destination
    else
      FileUtils.mv file, destination
    end
    FileUtils.chmod(0o644, destination)
    ProgramTaskFiles.publish!(self)
  end

  def remove_scorm_data()
    reject_program_change! if inherited_from_program?
    if has_scorm_data?
      FileUtils.rm task_scorm_data
    end

    reset_scorm_config()
    ProgramTaskFiles.publish!(self)
  end

  # Get the path to the task sheet - using the current abbreviation
  def task_sheet(create = true)
    task_sheet_with_abbreviation(abbreviation, create)
  end

  def task_resources(create = true)
    task_resources_with_abbreviation(abbreviation, create)
  end

  def task_assessment_resources(create = true)
    task_assessment_resources_with_abbreviation(abbreviation, create)
  end

  def overseer_resource_files
    return [] unless File.exist?(task_assessment_resources)

    files = []
    Zip::File.open(task_assessment_resources) do |zip_file|
      zip_file.each do |entry|
      next if entry.directory?
      # skip macOS metadata files and hidden files
      next if File.basename(entry.name).start_with?('._', '.')

      # remove top-level folder
      parts = entry.name.split('/', 2)
      files << "/#{parts.last}" unless parts.empty?
      end
    end
    files
  end

  def task_assessment_script(create = true)
    task_assessment_script_with_abbreviation(abbreviation, create)
  end

  def task_scorm_data(create = true)
    task_scorm_data_with_abbreviation(abbreviation, create)
  end

  def jplag_report
    task_jplag_report_with_abbreviation(abbreviation)
  end

  def related_tasks_with_files(consolidate_groups = true)
    tasks_with_files = tasks.joins(:project).where(projects: { enrolled: true }).select(&:has_pdf)

    if is_group_task? && consolidate_groups
      # group task so only select one member of each group
      seen_groups = []

      tasks_with_files = tasks_with_files.select do |t|
        if t.group.nil?
          result = false
        else
          result = seen_groups.exclude?(t.group)
          seen_groups << t.group if result
        end
        result
      end
    end

    tasks_with_files
  end

  # Read a file from the task definition resources.
  #
  # @param filename [String] The linked filename or path within the resource zip.
  # @return [String] The contents of the file, or nil if the file does not exist.
  def read_file_from_resources(filename)
    linked_resource = linked_task_resource
    return nil unless linked_resource || has_uploaded_task_resources?

    if linked_resource && !task_resource_zip?(linked_resource)
      return filename == linked_resource[:filename] ? File.binread(linked_resource[:path]) : nil
    end

    resource_path = linked_resource ? linked_resource[:path] : task_resources
    Zip::File.open(resource_path) do |zip_file|
      entry = zip_file.glob(filename).first
      return entry.get_input_stream.read if entry
    end

    nil
  end

  def linked_task_resource
    return unless has_task_resource_link?

    task_resource_link.unit_content_site.extract_file(task_resource_link.route)
  end

  def task_resource_zip?(resource)
    resource.present? && File.extname(resource[:filename]).casecmp('.zip').zero?
  end

  private

  def target_grade_enabled_for_unit
    return if unit.nil? || target_grade.nil? || unit.grade_value?(target_grade)

    errors.add(:target_grade, 'is not enabled for this unit')
  end

  def definition_file_paths(abbr)
    [
      task_sheet_with_abbreviation(abbr, false),
      task_resources_with_abbreviation(abbr, false),
      task_assessment_resources_with_abbreviation(abbr, false),
      task_assessment_script_with_abbreviation(abbr, false),
      task_scorm_data_with_abbreviation(abbr, false)
    ]
  end

  def delete_associated_files
    definition_file_paths(abbreviation).each { |path| File.delete(path) if File.file?(path) }
  end

  # Calculate the path to the task sheet using the provided abbreviation
  # This allows the path to be calculated on abbreviation change to allow files to
  # be moved
  def task_sheet_with_abbreviation(abbr, create = true)
    return module_task_definition.task_sheet(create) if module_task_definition

    task_path = FileHelper.task_file_dir_for_unit unit, create

    result_with_sanitised_path = "#{task_path}#{FileHelper.sanitized_path(abbr)}.pdf"
    result_with_sanitised_file = "#{task_path}#{FileHelper.sanitized_filename(abbr)}.pdf"

    if File.exist? result_with_sanitised_path
      result_with_sanitised_path
    else
      result_with_sanitised_file
    end
  end

  # Calculate the path to the task sheet using the provided abbreviation
  # This allows the path to be calculated on abbreviation change to allow files to
  # be moved
  def task_resources_with_abbreviation(abbr, create = true)
    return module_task_definition.task_resources(create) if module_task_definition

    task_path = FileHelper.task_file_dir_for_unit unit, create

    result_with_sanitised_path = "#{task_path}#{FileHelper.sanitized_path(abbr)}.zip"
    result_with_sanitised_file = "#{task_path}#{FileHelper.sanitized_filename(abbr)}.zip"

    if File.exist? result_with_sanitised_path
      result_with_sanitised_path
    else
      result_with_sanitised_file
    end
  end

  def task_assessment_resources_with_abbreviation(abbr, create = true)
    return module_task_definition.task_assessment_resources(create) if module_task_definition

    task_path = FileHelper.task_file_dir_for_unit unit, create

    result_with_sanitised_path = "#{task_path}#{FileHelper.sanitized_path(abbr)}-assessment.zip"
    result_with_sanitised_file = "#{task_path}#{FileHelper.sanitized_filename(abbr)}-assessment.zip"

    if File.exist? result_with_sanitised_path
      result_with_sanitised_path
    else
      result_with_sanitised_file
    end
  end

  def task_assessment_script_with_abbreviation(abbr, create = true)
    return module_task_definition.task_assessment_script(create) if module_task_definition

    task_path = FileHelper.task_file_dir_for_unit unit, create

    result_with_sanitised_path = "#{task_path}#{FileHelper.sanitized_path(abbr)}-assessment-script.txt"
    result_with_sanitised_file = "#{task_path}#{FileHelper.sanitized_filename(abbr)}-assessment-script.txt"

    # TODO: currently its saving 1_P instead of 1.1P
    if !File.exist?(result_with_sanitised_path) && create
      FileUtils.mkdir_p(File.dirname(result_with_sanitised_path))
      File.write(result_with_sanitised_path, '')
    end

    if File.exist? result_with_sanitised_path
      result_with_sanitised_path
    else
      result_with_sanitised_file
    end
  end

  # Calculate the path to the SCORM containzer zip file using the provided abbreviation
  # This allows the path to be calculated on abbreviation change to allow files to
  # be moved
  def task_scorm_data_with_abbreviation(abbr, create = true)
    return module_task_definition.task_scorm_data(create) if module_task_definition

    task_path = FileHelper.task_file_dir_for_unit unit, create

    result_with_sanitised_path = "#{task_path}#{FileHelper.sanitized_path(abbr)}.scorm.zip"
    result_with_sanitised_file = "#{task_path}#{FileHelper.sanitized_filename(abbr)}.scorm.zip"

    if File.exist? result_with_sanitised_path
      result_with_sanitised_path
    else
      result_with_sanitised_file
    end
  end

  def task_jplag_report_with_abbreviation(abbr)
    task_path = FileHelper.task_jplag_report_dir unit

    result_with_sanitised_path = "#{task_path}#{FileHelper.sanitized_path(abbr)}-result.jplag"
    result_with_sanitised_file = "#{task_path}#{FileHelper.sanitized_filename(abbr)}-result.jplag"

    if File.exist? result_with_sanitised_path
      result_with_sanitised_path
    else
      result_with_sanitised_file
    end
  end

  def reset_scorm_config()
    self.scorm_enabled = false
    self.scorm_allow_review = false
    self.scorm_bypass_test = false
    self.scorm_time_delay_enabled = false
    self.scorm_attempt_limit = 0
  end
end
