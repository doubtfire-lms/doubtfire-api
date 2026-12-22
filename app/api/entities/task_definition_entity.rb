require 'entities/task_prerequisite_entity'
require 'entities/unit_content_link_entity'

module Entities
  class TaskDefinitionEntity < Grape::Entity
    format_with(:date_only) do |date|
      date&.strftime('%Y-%m-%d')
    end

    expose :id
    expose :module_task_definition_id, expose_nil: false
    expose :abbreviation
    expose :name
    expose :description
    expose :allow_student_skill_selection do |task_definition|
      task_definition.allow_student_skill_selection? && task_definition.upload_requirements.present?
    end
    expose :weighting
    expose :target_grade

    with_options(format_with: :date_only) do
      expose :target_date
      expose :due_date
      expose :start_date
    end

    expose :grade_due_date_overrides, as: :grade_due_dates, expose_nil: false do |task_definition, options|
      # The original per-task query has no ORDER BY; bulk preloading can return a different array order.
      if options[:preloaded_unit] && task_definition.grade_due_dates.size > 1
        task_definition.grade_due_dates.reload
      end
      task_definition.grade_due_date_overrides
    end

    expose :upload_requirements, expose_nil: false do |task_definition, options|
      if options[:include_task_config]
        task_definition.upload_requirements
      else
        # Filter out turn it in details
        task_definition.upload_requirements.map { |r| r.except('tii_check', 'tii_pct') } unless task_definition.upload_requirements.nil?
      end
    end

    expose :tutorial_stream_abbr do |task_definition, options|
      task_definition.tutorial_stream.abbreviation unless task_definition.tutorial_stream.nil?
    end
    expose :plagiarism_warn_pct, if: :include_task_config
    expose :restrict_status_updates, if: :include_task_config
    expose :staff_managed_task
    expose :group_set_id, expose_nil: false
    expose :preference_group_set_id, expose_nil: false
    expose :has_task_sheet?, as: :has_task_sheet
    expose :has_task_resources?, as: :has_task_resources
    expose :has_uploaded_task_resources?, as: :has_uploaded_task_resources, if: :include_task_config
    expose :has_task_assessment_resources?, as: :has_task_assessment_resources, if: :include_task_config
    expose :has_task_assessment_script?, as: :has_task_assessment_script, if: :include_task_config
    expose :has_scorm_data?, as: :has_scorm_data
    expose :has_content_link?, as: :has_content_link
    expose :content_link, using: UnitContentLinkEntity
    expose :has_task_resource_link?, as: :has_task_resource_link
    expose :task_resource_link, using: UnitContentLinkEntity
    expose :scorm_enabled
    expose :scorm_allow_review
    expose :scorm_bypass_test
    expose :scorm_time_delay_enabled
    expose :scorm_attempt_limit
    expose :has_jplag_report?, as: :has_jplag_report, if: :include_task_config
    expose :is_graded
    expose :max_quality_pts
    expose :overseer_image_id, if: :include_task_config, expose_nil: false
    expose :assessment_enabled
    expose :similarity_language, if: :include_task_config, expose_nil: false
    expose :assess_in_portfolio_only
    expose :requires_discussion
    expose :use_resources_for_jplag_base_code, if: :include_task_config
    expose :lock_assessments_to_tutorial_stream, if: :include_task_config

    expose :learning_outcomes, using: LearningOutcomeEntity, as: :ilos
    expose :task_prerequisites, using: TaskPrerequisiteEntity, if: :preloaded_unit

    expose :discussion_prompts_count do |task_def|
      task_def.effective_discussion_prompts.size
    end

    expose :effective_overseer_steps, as: :overseer_steps, using: OverseerStepEntity
    expose :overseer_resource_files, if: :include_task_config

    expose :submission_opens_on
  end
end
