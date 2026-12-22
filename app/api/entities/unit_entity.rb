require 'entities/unit_content_link_entity'

module Entities
  class UnitEntity < Grape::Entity
    format_with(:date_only) do |date|
      date&.strftime('%Y-%m-%d')
    end

    def is_staff?(my_role)
      [Role.tutor_id, Role.convenor_id, Role.admin_id, Role.auditor_id].include?(my_role.id) unless my_role.nil?
    end

    def can_read_unit_config?(my_role)
      [Role.convenor_id, Role.admin_id, Role.auditor_id].include?(my_role.id) unless my_role.nil?
    end

    expose :code
    expose :id
    expose :unit_definition_id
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
    expose :learning_module
    expose :program_definition_id
    expose :program_id
    expose :inherited_records, unless: :summary_only do |unit|
      unit.program_id? ? ProgramSyncLink.inherited_ids(unit) : {}
    end
    expose :program_staff_roles, unless: :summary_only, if: ->(_unit, options) { can_read_unit_config?(options[:my_role]) } do |unit|
      unit.program_id? ? ProgramSyncLink.active_staff_roles(unit) : {}
    end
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
      if options[:preloaded_unit]
        unit.unit_roles.select { |unit_role| [Role.convenor_id, Role.tutor_id].include?(unit_role.role_id) }
      else
        unit.staff
      end
    end
    expose :tutorials, using: TutorialEntity, unless: :summary_only
    # expose :tutorial_enrolments, using: TutorialEnrolmentEntity, unless: :summary_only, if: lambda { |unit, options| is_staff?(options[:my_role]) }

    expose :task_definitions, using: TaskDefinitionEntity, unless: :summary_only do |unit, options|
      if options[:preloaded_unit]
        task_definitions_by_id = unit.task_definitions.index_by(&:id)
        options[:ordered_task_definition_ids].map do |id|
          task_definition = task_definitions_by_id.fetch(id)
          links = options[:task_content_links].fetch(id, {})
          task_definition.use_loaded_content_links(
            content_link: links['task_definition'],
            task_resource_link: links['task_definition_resource']
          )
          task_definition
        end
      else
        unit.ordered_task_definitions
      end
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
