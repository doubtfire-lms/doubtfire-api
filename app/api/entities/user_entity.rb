module Entities
  class UserEntity < Grape::Entity
    expose :id
    expose :student_id, unless: :minimal
    expose :email
    expose :first_name
    expose :last_name
    expose :username
    expose :nickname
    expose :receive_task_notifications, unless: :minimal
    expose :receive_portfolio_notifications, unless: :minimal
    expose :receive_feedback_notifications, unless: :minimal
    expose :opt_in_to_research, unless: :minimal
    expose :has_run_first_time_setup, unless: :minimal
    expose :timezone, unless: :minimal
    expose :auto_timezone, unless: :minimal
    expose :created_at, unless: :minimal

    expose :accepted_tii_eula, unless: :minimal, if: ->(user, options) { TurnItIn.enabled? } do |user, options|
      if TiiActionFetchFeaturesEnabled.eula_required?
        TurnItIn.eula_version == user.tii_eula_version
      else
        true
      end
    end

    expose :system_role, unless: :minimal do |user, options|
      user.role.presence&.name
    end
    expose :observe_all_units, unless: :minimal do |user, _options|
      user.observe_all_units?
    end
  end
end
