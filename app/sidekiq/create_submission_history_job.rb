class CreateSubmissionHistoryJob
  include Sidekiq::Job
  include LogHelper

  sidekiq_options queue: 'default',
                  lock: :until_executed,
                  lock_args_method: ->(args) { [args.first, 'submission-history'] },
                  on_conflict: :reject,
                  retry: false

  def perform(task_id, submission_timestamp, test_submission)
    task = Task.find(task_id)
    history = SubmissionHistory.create_archive!(task, submission_timestamp)

    return unless task.overseer_enabled? || test_submission

    assessment = OverseerAssessment.create_for(history, test_submission, task: task)
    return if assessment.nil?

    module_assessment = task.shared_task_id? || task.module_source?
    assessment.update!(student_notified_at: Time.current) if test_submission
    result = assessment.send_to_overseer(test_submission: test_submission, task: task)
    assessment.update!(status: :failed) if module_assessment && result.is_a?(Hash) && result[:error].present?
  rescue StandardError => e
    logger.error e
    Sentry.capture_exception(e, extra: { task_id: task_id }) if defined?(Sentry)
    assessment&.update(status: :failed) if module_assessment
  ensure
    SubmissionHistory.clear_pending(task) if task
  end
end
