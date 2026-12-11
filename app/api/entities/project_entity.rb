module Entities
  class ProjectEntity < Grape::Entity
    expose :id
    expose :campus_id
    # Staff may read this project without permission to fetch its student via /users/:id.
    expose :student, using: Entities::Minimal::MinimalUserEntity,
                     if: ->(project, options) { !options[:for_student] || (options[:in_project] && options[:user]&.id != project.user_id) }
    expose :user_id, if: :for_student
    expose :unit, if: ->(status, options) { options[:for_student] || options[:summary_only] }, using: Entities::Minimal::MinimalUnitEntity
    expose :unit_id, if: :for_student, unless: :summary_only

    expose :enrolled, unless: :for_student
    expose :target_grade

    expose :required_module_tasks, if: ->(project, options) { options[:in_project] && project.unit.learning_module? } do |project|
      StudentLearningModules.new(project.student).required_unit_codes(project.unit)
    end

    expose :module_task_placements, if: ->(project, options) { options[:in_project] && project.unit.learning_module? && options[:user]&.id == project.user_id } do |project|
      StudentLearningModules.new(project.student).placements_for(project.unit)
    end

    expose :spec_con_days

    expose :submitted_grade, unless: :summary_only
    expose :portfolio_files, unless: :summary_only
    expose :compile_portfolio, unless: :summary_only
    expose :portfolio_available
    expose :portfolio_submission_date, if: :for_staff
    expose :uses_draft_learning_summary, unless: :summary_only

    expose :task_stats, as: :stats, unless: :for_student

    expose :tasks, using: TaskEntity, unless: :summary_only do |project, options|
      project.task_details_for_shallow_serializer(options[:user])
    end

    expose :tutorial_enrolments, using: TutorialEnrolmentEntity, unless: :summary_only
    expose :groups, using: GroupEntity, unless: :summary_only

    expose :grade, if: :for_staff
    expose :grade_rationale, if: :for_staff

    expose :escalation_attempts_remaining
  end
end
