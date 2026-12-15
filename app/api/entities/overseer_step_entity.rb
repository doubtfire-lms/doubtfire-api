module Entities
  class OverseerStepEntity < Grape::Entity
    expose :id
    expose :task_definition_id

    expose :display_name
    expose :display_description
    expose :step_type
    expose :enabled

    with_options(if: :include_task_config) do
      expose :name
      expose :description
      expose :run_command
      expose :timeout
      expose :sort_order
      expose :partial_output_diff
      expose :stdin_input_file
      expose :expected_output_file
      expose :feedback_message

      expose :status_on_success do |overseer_step|
        TaskStatus.find_by(id: overseer_step.status_on_success_id)&.status_key || 'no_change'
      end

      expose :status_on_failure do |overseer_step|
        TaskStatus.find_by(id: overseer_step.status_on_failure_id)&.status_key || 'no_change'
      end

      expose :halt_on_success
      expose :halt_on_failure
      expose :show_expected_output
      expose :show_stdin
      expose :show_stdout
    end
  end
end
