require 'grape'
module Feedback
  class FeedbackChipApi < Grape::API
    helpers AuthenticationHelpers
    helpers AuthorisationHelpers
    helpers MimeCheckHelpers
    helpers CsvHelper
    helpers FileHelper

    before do
      authenticated?
    end

    desc "Get all feedback chips for a context"
    params do
      requires :context_type_plural, type: String, desc: 'The context - a unit or task_definition', values: %w[units task_definitions]
      requires :context_id, type: Integer, desc: 'The ID of the context'
    end
    get '/:context_type_plural/:context_id/feedback_chips' do
      context_class = params[:context_type_plural] == 'units' ? Unit : TaskDefinition
      context_model = context_class.find(params[:context_id])

      unless authorise? current_user, context_model, :get_feedback_chips
        error!({ error: 'You are not authorised to view feedback chips in this context.' }, 403)
      end

      learning_outcomes = context_model.learning_outcomes
      feedback_chips = FeedbackChip.where(learning_outcome_id: learning_outcomes.pluck(:id))
      present feedback_chips, with: Feedback::Entities::FeedbackChipEntity
    end

    desc "Get all feedback chips for a global context"
    get '/global/feedback_chips' do
      unless authorise? current_user, User, :get_feedback_chips
        error!({ error: 'You are not authorised to view feedback chips globally.' }, 403)
      end

      present Feedback::FeedbackChip.global_chips, with: Feedback::Entities::FeedbackChipEntity
    end

    desc 'Add a feedback chip to a learning outcome'
    params do
      requires :chip_text, type: String, desc: 'The title of the feedback chip'
      optional :parent_chip_id, type: Integer, desc: 'The parent chip ID of the feedback chip'
      requires :learning_outcome_id, type: Integer, desc: 'The learning outcome of the feedback chip'
      requires :description, type: String, desc: 'The description of the feedback chip'
      optional :task_status, type: String, desc: 'The task status of the feedback template chip'
      optional :comment_text, type: String, desc: 'The comment text of the feedback template chip'
      optional :summary_text, type: String, desc: 'The summary text of the feedback template chip'
      requires :type, type: String, desc: 'The type of the feedback chip (template or group)'
    end
    post '/feedback_chips' do
      learning_outcome = LearningOutcome.find(params[:learning_outcome_id])

      unless authorise? current_user, learning_outcome, :create_feedback_chips
        error!({ error: 'You are not authorised to create feedback chips.' }, 403)
      end

      chip_class = params[:type] == 'template' ? FeedbackTemplateChip : FeedbackGroupChip
      chip = chip_class.create(declared(params, include_missing: false).except(:type))

      if params[:type] == 'group'

        if learning_outcome.context_type == 'TaskDefinition'
          task_definition = TaskDefinition.find(learning_outcome.context_id)
          unit = task_definition.unit
          group_id = "#{unit.id}-#{task_definition.id}-#{learning_outcome.abbreviation}-#{chip.chip_text}"
        elsif learning_outcome.context_type == 'Unit'
          unit = Unit.find(learning_outcome.context_id)
          group_id = "#{unit.id}-#{learning_outcome.abbreviation}-#{chip.chip_text}"
        elsif learning_outcome.context_type.nil? && learning_outcome.context_id.nil?
          group_id = "global-#{learning_outcome.abbreviation}-#{chip.chip_text}"
        else
          error!({ error: 'Invalid context type' }, 400)
        end
        chip.update(summary_text: group_id)
      end
      entity = params[:type] == 'template' ? Entities::FeedbackTemplateChipEntity : Entities::FeedbackGroupChipEntity
      present chip, with: entity
    end

    desc 'Update a feedback chip'
    params do
      requires :id, type: Integer, desc: 'The ID of the feedback chip'
      optional :chip_text, type: String, desc: 'The title of the feedback chip'
      optional :parent_chip_id, type: Integer, desc: 'The parent chip ID of the feedback chip'
      # optional :learning_outcome_id, type: Integer, desc: 'The learning outcome of the feedback chip'
      optional :description, type: String, desc: 'The description of the feedback chip'
      optional :task_status, type: String, desc: 'The task status of the feedback template chip'
      optional :comment_text, type: String, desc: 'The comment text of the feedback template chip'
      optional :summary_text, type: String, desc: 'The summary text of the feedback template chip'
      # optional :type, type: String, desc: 'The type of the feedback chip (template or group)'
    end
    put '/feedback_chips/:id' do
      chip = FeedbackChip.find(params[:id])

      unless authorise? current_user, chip, :update_chip
        error!({ error: 'You are not authorised to update feedback chips.' }, 403)
      end

      chip.update(declared(params, include_missing: false).except(:type))

      # Ensure we have the right group ID for group chips
      if chip.type == 'Feedback::FeedbackGroupChip' && params.key?(:chip_text)
        learning_outcome = chip.learning_outcome
        if learning_outcome.context_type == 'TaskDefinition'
          task_definition = learning_outcome.context
          unit = task_definition.unit
          group_chip_id = "#{unit.id}-#{task_definition.id}-#{learning_outcome.abbreviation}-#{chip.chip_text}"
        elsif learning_outcome.context_type == 'Unit'
          unit = Unit.find(learning_outcome.context_id)
          group_chip_id = "#{unit.id}-#{learning_outcome.abbreviation}-#{chip.chip_text}"
        elsif learning_outcome.context_type.nil? && learning_outcome.context_id.nil?
          group_chip_id = "global-#{learning_outcome.abbreviation}-#{chip.chip_text}"
        else
          error!({ error: 'Invalid context type' }, 400)
        end
        chip.update(comment_text: group_chip_id)
      end

      entity = chip.type == 'Feedback::FeedbackTemplateChip' ? Entities::FeedbackTemplateChipEntity : Entities::FeedbackGroupChipEntity
      present chip, with: entity
    end

    desc 'Delete a feedback chip'
    params do
      requires :id, type: Integer, desc: 'The ID of the feedback chip'
    end
    delete '/feedback_chips/:id' do
      chip = FeedbackChip.find(params[:id])

      unless authorise? current_user, chip, :delete_feedback_chips
        error!({ error: 'You are not authorised to delete feedback chips.' }, 403)
      end

      chip.destroy
      nil
    end

    desc 'Track usage of a feedback template chip by a tutor'
    params do
      requires :id, type: Integer, desc: 'The ID of the feedback template chip'
      requires :tutor_id, type: Integer, desc: 'The ID of the tutor'
    end
    post '/feedback_template_chip/:id/track_usage' do
      chip = FeedbackTemplateChip.find(params[:id])
      tutor = Tutor.find(params[:tutor_id])

      chip.track_usage_by_tutor(tutor)
      nil
    end

    desc 'Download the feedback chips for a specific outcome' # change to specific context rather than outcome
    params do
      requires :id, type: Integer, desc: 'The ID of the learning outcome'
      requires :context_type_plural, type: String, desc: 'The context - a unit or task_definition', values: %w[units task_definitions]
      requires :context_id, type: Integer, desc: 'The ID of the context'
    end
    get '/:context_type_plural/:context_id/outcomes/:id/feedback_chips/csv' do
      context_class = params[:context_type_plural] == 'units' ? Unit : TaskDefinition
      context_model = context_class.find(params[:context_id])

      unless authorise? current_user, context_model, :create_feedback_chips
        error!({ error: 'You are not authorised to download feedback chips in this context.' }, 403)
      end

      learning_outcome = context_model.learning_outcomes.find(params[:id])
      title = learning_outcome.abbreviation

      content_type 'application/octet-stream'
      header['Content-Disposition'] = "attachment; filename=#{title}-FeedbackChips.csv"
      header['Access-Control-Expose-Headers'] = 'Content-Disposition'
      env['api.format'] = :binary
      learning_outcome.export_feedback_chips_to_csv
    end

    desc 'Download the feedback chips for a specific context'
    params do
      requires :context_id, type: Integer, desc: 'The ID of the context'
      optional :includes_tlos, type: Boolean, desc: 'Include TLOs in the export'
      requires :context_type_plural, type: String, desc: 'The context - a unit or task_definition', values: %w[units task_definitions]
    end
    get '/:context_type_plural/:context_id/feedback_chips/csv' do
      include_tlos = params[:includes_tlos] || false
      context_class = params[:context_type_plural] == 'units' ? Unit : TaskDefinition
      context_model = context_class.find(params[:context_id])

      unless authorise? current_user, context_model, :create_feedback_chips
        error!({ error: 'You are not authorised to download feedback chips in this context.' }, 403)
      end

      title = context_model.name

      content_type 'application/octet-stream'
      header['Content-Disposition'] = "attachment; filename=#{title}-FeedbackChips.csv"
      header['Access-Control-Expose-Headers'] = 'Content-Disposition'
      env['api.format'] = :binary

      context_model.export_feedback_chips_to_csv(include_tlos: include_tlos)
    end

    desc 'Upload the feedback chips for a specified outcome from a csv' # change to specific context rather than outcome
    params do
      requires :file, type: File, desc: 'CSV upload file.'
      requires :id, type: Integer, desc: 'The id of the learning outcome'
      requires :context_type_plural, type: String, desc: 'The context - a unit or task_definition', values: %w[units task_definitions]
      requires :context_id, type: Integer, desc: 'The ID of the context'
    end
    post '/:context_type_plural/:context_id/outcomes/:id/feedback_chips/csv' do
      # check mime is correct before uploading
      ensure_csv!(params[:file][:tempfile])

      context_class = params[:context_type_plural] == 'units' ? Unit : TaskDefinition
      context_model = context_class.find(params[:context_id])
      learning_outcome = context_model.learning_outcomes.find(params[:id])

      unless authorise? current_user, learning_outcome, :upload_csv
        error!({ error: 'Not authorised to upload CSV of feedback chips for this outcome' }, 403)
      end

      # Actually import...
      Feedback::FeedbackChip.import_feedback_chips_from_csv(params[:file][:tempfile], 'LearningOutcome', learning_outcome)
    end

    desc 'Upload the feedback chips for a specified context from a csv'
    params do
      requires :file, type: File, desc: 'CSV upload file.'
      requires :context_type_plural, type: String, desc: 'The context - a unit or task_definition', values: %w[units task_definitions]
      requires :context_id, type: Integer, desc: 'The ID of the context'
    end
    post '/:context_type_plural/:context_id/feedback_chips/csv' do
      # check mime is correct before uploading
      ensure_csv!(params[:file][:tempfile])

      context_class = params[:context_type_plural] == 'units' ? Unit : TaskDefinition
      context_model = context_class.find(params[:context_id])
      context_type = context_class.name

      unless authorise? current_user, context_model, :create_feedback_chips
        error!({ error: "Not authorised to upload CSV of feedback chips for #{context_type}" }, 403)
      end

      # Actually import...
      Feedback::FeedbackChip.import_feedback_chips_from_csv(params[:file][:tempfile], context_type, context_model)
    end

    desc 'Download the feedback chips for a global context'
    get '/global/feedback_chips/csv' do
      unless authorise? current_user, User, :create_feedback_chips
        error!({ error: 'You are not authorised to download feedback chips globally.' }, 403)
      end

      title = 'Global_Learning_Outcomes'

      content_type 'application/octet-stream'
      header['Content-Disposition'] = "attachment; filename=#{title}-FeedbackChips.csv"
      header['Access-Control-Expose-Headers'] = 'Content-Disposition'
      env['api.format'] = :binary

      glos = LearningOutcome.where(context_id: nil, context_type: nil)
      CSV.generate do |row|
        row << Feedback::FeedbackChip.csv_header
        glos.each do |lo|
          lo.feedback_chips.each do |chip|
            chip.add_csv_row row
          end
        end
      end
    end

    desc 'Upload the feedback chips for a global context from a csv'
    params do
      requires :file, type: File, desc: 'CSV upload file.'
    end
    post '/global/feedback_chips/csv' do
      # check mime is correct before uploading
      ensure_csv!(params[:file][:tempfile])

      unless authorise? current_user, User, :create_feedback_chips
        error!({ error: 'Not authorised to upload CSV of feedback' }, 403)
      end

      Feedback::FeedbackChip.import_feedback_chips_from_csv(params[:file][:tempfile], nil, nil)
    end
  end
end
