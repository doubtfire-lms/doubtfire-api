# frozen_string_literal: true

class WeeklySummaryAssessments
  def initialize(unit, week)
    @unit = unit
    @week = week
    @weekly_by_stream = counts_for(week)
    @weekly_by_assessor = Hash.new(0)
    @weekly_by_stream.each do |(assessor_id, _stream_id), count|
      @weekly_by_assessor[assessor_id] += count
    end
  end

  def weekly_count(assessor_id, stream_id: nil)
    return @weekly_by_assessor[assessor_id] if stream_id.nil?

    @weekly_by_stream.fetch([assessor_id, stream_id], 0)
  end

  def total_count(assessor_id, stream_id:)
    @total_by_stream ||= counts_for(...@week.end)
    @total_by_stream.fetch([assessor_id, stream_id], 0)
  end

  private

  def counts_for(period)
    # Group members have separate tasks and can have slightly different submission
    # times. Use the submitter's copy to count each shared attempt once.
    attempts = TaskSubmission.joins(task: [:project, :task_definition])
                             .left_joins(task: :group_submission)
                             .where(projects: { unit_id: @unit.id }, task_definitions: { unit_id: @unit.id })
                             .where(assessor_id: @unit.staff.select(:user_id), assessment_time: period)
                             .where.not(submission_time: nil)
                             .where('tasks.group_submission_id IS NULL OR tasks.project_id = group_submissions.submitted_by_project_id')
                             .select(:assessor_id, :task_id, :submission_time, 'task_definitions.tutorial_stream_id')
                             .distinct

    # Apply the reporting window before collapsing repeated assessments by the same staff member.
    TaskSubmission.from(attempts, :task_submissions).group(:assessor_id, :tutorial_stream_id).count
  end
end
