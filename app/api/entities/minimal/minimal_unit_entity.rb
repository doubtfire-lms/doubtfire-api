module Entities
  module Minimal
    class MinimalUnitEntity < Grape::Entity
      format_with(:date_only) do |date|
        date&.strftime('%Y-%m-%d')
      end

      expose :code
      expose :id
      expose :name
      expose :my_role do |unit, options|
        role = unit.role_for(options[:user])
        role&.name
      end
      expose :learning_module
      expose :teaching_period_id, expose_nil: false

      with_options(format_with: :date_only) do
        expose :start_date
        expose :end_date
        expose :last_teaching_date
      end

      expose :active
      expose :grade_values
      expose :grade_definitions
      expose :discuss_timeout_enabled, unless: :summary_only
      expose :discuss_timeout_active?, as: :discuss_timeout_active, unless: :summary_only
      expose :discuss_timeout_expire_days, unless: :summary_only
    end
  end
end
