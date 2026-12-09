require 'json'

class ModuleTaskDefinition < ApplicationRecord
  SHARED_TASK_ATTRIBUTES = %w[
    name description abbreviation upload_requirements restrict_status_updates staff_managed_task
    requires_discussion assess_in_portfolio_only max_quality_pts assessment_enabled overseer_image_id
    plagiarism_warn_pct similarity_language use_resources_for_jplag_base_code
    lock_assessments_to_tutorial_stream scorm_enabled scorm_allow_review scorm_bypass_test
    scorm_time_delay_enabled scorm_attempt_limit
  ].freeze

  belongs_to :learning_module
  belongs_to :overseer_image, optional: true

  has_many :task_definitions, dependent: :restrict_with_error
  has_many :module_tasks, dependent: :restrict_with_error
  has_many :module_task_prerequisites, dependent: :destroy
  has_many :prerequisites, through: :module_task_prerequisites, source: :prerequisite
  has_many :required_by_prerequisites,
           class_name: 'ModuleTaskPrerequisite',
           foreign_key: :prerequisite_id,
           inverse_of: :prerequisite,
           dependent: :restrict_with_error
  has_many :overseer_steps, dependent: :destroy
  has_many :discussion_prompts, dependent: :destroy
  has_many :learning_outcomes, as: :context, dependent: :destroy

  serialize :upload_requirements, coder: JSON

  before_validation :default_upload_requirements

  validates :name,
            presence: true,
            allowed_characters: { type: :title },
            uniqueness: { scope: :learning_module_id }
  validates :abbreviation, presence: true, uniqueness: { scope: :learning_module_id }
  validates :description, length: { maximum: 4095 }, allow_blank: true
  validates :max_quality_pts,
            numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 100 }
  validate :valid_upload_requirements

  after_update :update_unit_placements, if: -> { saved_changes.keys.intersect?(SHARED_TASK_ATTRIBUTES) }

  def shared_task_attributes
    attributes.slice(*SHARED_TASK_ATTRIBUTES)
  end

  def default_upload_requirements
    self.upload_requirements ||= []
  end

  def valid_upload_requirements
    unless upload_requirements.is_a?(Array) && upload_requirements.all? { |item| item.is_a?(Hash) && item['key'].present? && item['name'].present? && %w[document image code zip].include?(item['type']) }
      errors.add(:upload_requirements, 'must contain named document, image, code or zip files')
      return
    end
    if upload_requirements.any? { |item| !TaskDefinition.valid_upload_requirement_filename?(item['name']) }
      errors.add(:upload_requirements, 'must use valid filenames')
    end
    if assessment_enabled? && upload_requirements.none? { |item| item['submission_history'] == true }
      errors.add(:upload_requirements, 'must retain submission history when Overseer is enabled')
    end
  end

  def update_unit_placements
    task_definitions.find_each(&:save!)
  end

  def copy_shared_details!(placement)
    placement.overseer_steps.destroy_all
    overseer_steps.find_each do |step|
      placement.overseer_steps.create!(step.attributes.except('id', 'task_definition_id', 'module_task_definition_id', 'created_at', 'updated_at'))
    end

    placement.discussion_prompts.destroy_all
    discussion_prompts.find_each do |prompt|
      placement.discussion_prompts.create!(content: prompt.content, priority: prompt.priority)
    end
  end

  def update_unit_placement_details!
    task_definitions.find_each { |placement| copy_shared_details!(placement) }
  end

  def shared_file_path(kind, create: true)
    allowed = %w[task_sheet task_resources assessment_resources assessment_script scorm_data].freeze
    raise ArgumentError, 'Unknown module resource' unless allowed.include?(kind.to_s)

    root = Doubtfire::Application.config.student_work_dir
    directory = File.join(root, 'module_task_definitions', id.to_s)
    FileUtils.mkdir_p(directory) if create
    extension = { 'task_sheet' => 'pdf', 'assessment_script' => 'txt' }.fetch(kind.to_s, 'zip')
    File.join(directory, "#{kind}.#{extension}")
  end
end
