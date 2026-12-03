require 'entities/unit_content_link_entity'

module Entities
  class UnitEntity < Grape::Entity
    format_with(:date_only) do |date|
      date.strftime('%Y-%m-%d')
    end

    # Associations GET /units/:id preloads; render with preloaded_options to use them
    PRELOAD_INCLUDES = [
      { unit_roles: [:role, :user] },
      { task_definitions: [:tutorial_stream, :overseer_steps, :discussion_prompts, :grade_due_dates, { learning_outcomes: :linked_outcomes }] },
      { learning_outcomes: :linked_outcomes },
      { unit_content_links: :unit_content_site },
      { tutorial_streams: :activity_type },
      { tutorials: [{ unit_role: :user }, :tutorial_stream] },
      :group_sets,
      :groups
    ].freeze

    def self.preloaded_options(unit, my_unit_role)
      {
        preloaded_unit: true,
        my_unit_role_id: my_unit_role&.id,
        tutorial_student_counts: Tutorial.student_counts(unit.tutorials.map(&:id)),
        group_student_counts: Group.student_counts(unit.groups.map(&:id))
      }
    end

    def self.ordered_task_definitions(unit, options)
      return unit.ordered_task_definitions unless options[:preloaded_unit]

      # Matches ORDER BY start_date, abbreviation under MySQL's case-insensitive collation (NULLs first)
      task_definitions = unit.task_definitions.sort_by do |td|
        [td.start_date.nil? ? 0 : 1, td.start_date, td.abbreviation.nil? ? 0 : 1, td.abbreviation.to_s.upcase]
      end
      task_definitions.each { |td| td.use_loaded_content_links(unit.unit_content_links) }
    end

    def self.staff(unit, options)
      return unit.staff unless options[:preloaded_unit]

      staff_role_ids = [Role.convenor_id, Role.tutor_id]
      unit.unit_roles.select { |unit_role| staff_role_ids.include?(unit_role.role_id) }
    end

    def is_staff?(my_role)
      [Role.tutor_id, Role.convenor_id, Role.admin_id, Role.auditor_id].include?(my_role.id) unless my_role.nil?
    end

    def can_read_unit_config?(my_role)
      [Role.convenor_id, Role.admin_id, Role.auditor_id].include?(my_role.id) unless my_role.nil?
    end

    expose :code
    expose :id
    expose :name
    expose :my_role do |unit, options|
      role = options[:my_role]
      role = unit.role_for(options[:user]) if role.nil?
      role.nil? && options[:user]&.observe_all_units? ? 'Convenor' : role&.name
    end
    expose :main_convenor_id, unless: :summary_only
    expose :main_convenor_user_id, if: :summary_only do |unit, options|
      unit.main_convenor.user_id
    end

    expose :description
    expose :teaching_period_id, expose_nil: false

    with_options(format_with: :date_only) do
      expose :start_date
      expose :end_date
      expose :last_teaching_date
      expose :portfolio_auto_generation_date, unless: :summary_only, if: lambda { |unit, options| is_staff?(options[:my_role]) }, expose_nil: false
    end

    expose :current_unit_week do |unit|
      unit.week_number(Time.current)
    end

    expose :active
    expose :grade_values
    expose :grade_definitions
    expose :has_main_content_site?, as: :has_main_content_site, unless: :summary_only
    expose :main_content_site_id, unless: :summary_only do |unit|
      unit.unit_content_sites.find_by(is_main: true)&.id
    end
    expose :content_site_versions, unless: :summary_only do |unit|
      unit.unit_content_sites.pluck(:id, :content_version).to_h
    end
    expose :unit_content_links,
           as: :content_links,
           using: UnitContentLinkEntity,
           unless: :summary_only

    expose :overseer_image_id, unless: :summary_only, if: lambda { |unit, options| can_read_unit_config?(options[:my_role]) }
    expose :assessment_enabled, unless: :summary_only

    expose :auto_apply_extension_before_deadline, unless: :summary_only, if: lambda { |unit, options| is_staff?(options[:my_role]) }
    expose :send_notifications, unless: :summary_only, if: lambda { |unit, options| is_staff?(options[:my_role]) }
    expose :generate_weekly_summaries, unless: :summary_only, if: lambda { |unit, options| is_staff?(options[:my_role]) }
    expose :enable_sync_enrolments, unless: :summary_only, if: lambda { |unit, options| is_staff?(options[:my_role]) }
    expose :enable_sync_timetable, unless: :summary_only, if: lambda { |unit, options| is_staff?(options[:my_role]) }
    expose :draft_task_definition_id, unless: :summary_only, if: lambda { |unit, options| is_staff?(options[:my_role]) }
    expose :allow_student_extension_requests, unless: :summary_only
    expose :extension_weeks_on_resubmit_request, unless: :summary_only, if: lambda { |unit, options| is_staff?(options[:my_role]) }
    expose :allow_student_change_tutorial, unless: :summary_only
    expose :allow_flexible_dates, unless: :summary_only
    expose :mark_late_submissions_as_assess_in_portfolio, unless: :summary_only

    expose :learning_outcomes, using: LearningOutcomeEntity, as: :ilos, unless: :summary_only
    expose :tutorial_streams, using: TutorialStreamEntity, unless: :summary_only

    # Expose staff before tutorials, so that their details are available
    expose :staff, using: UnitRoleEntity, unless: :summary_only do |unit, options|
      UnitEntity.staff(unit, options)
    end
    expose :tutorials, using: TutorialEntity, unless: :summary_only
    # expose :tutorial_enrolments, using: TutorialEnrolmentEntity, unless: :summary_only, if: lambda { |unit, options| is_staff?(options[:my_role]) }

    expose :task_definitions, using: TaskDefinitionEntity, unless: :summary_only do |unit, options|
      UnitEntity.ordered_task_definitions(unit, options)
    end
    expose :group_sets, using: GroupSetEntity, unless: :summary_only
    expose :groups, using: GroupEntity, unless: :summary_only
    # expose :group_memberships, using: GroupMembershipEntity, unless: :summary_only do |unit, options|
    #   unit.group_memberships.where(active: true)
    # end

    expose :feedback_warning_threshold_days, unless: :summary_only, if: lambda { |unit, options| is_staff?(options[:my_role]) }
    expose :feedback_overflow_threshold_days, unless: :summary_only, if: lambda { |unit, options| is_staff?(options[:my_role]) }

    expose :discuss_timeout_enabled, unless: :summary_only
    expose :discuss_timeout_active?, as: :discuss_timeout_active, unless: :summary_only
    expose :discuss_timeout_warning_days, unless: :summary_only, if: lambda { |unit, options| is_staff?(options[:my_role]) }
    expose :discuss_timeout_expire_days, unless: :summary_only

    expose :enforce_feedback_before_discussed_in_class, if: lambda { |unit, options| is_staff?(options[:my_role]) }
  end
end
