# frozen_string_literal: true

require 'test_helper'

class WeeklySummaryAssessmentsTest < ActiveSupport::TestCase
  def setup
    @unit = create(:unit, student_count: 2, task_count: 1, unenrolled_student_count: 0,
                          part_enrolled_student_count: 0, inactive_student_count: 0)
    @first = @unit.employ_staff(create(:user, :tutor, first_name: 'Alex'), Role.tutor)
    @second = @unit.employ_staff(create(:user, :tutor, first_name: 'Jo'), Role.tutor)
    @task = @unit.active_projects.first.task_for_task_definition(@unit.task_definitions.first)
    @start = @unit.start_date.in_time_zone + 1.day
    @week = @start...(@start + 7.days)
  end

  def test_both_tutors_get_credit_when_one_marks_discuss_and_the_other_completes
    @unit.tutorials.first.update!(unit_role: @first)
    travel_to(@start) { assert @task.trigger_transition(trigger: 'ready_for_feedback', by_user: @task.project.user) }
    travel_to(@start + 1.hour) { assert @task.trigger_transition(trigger: 'discuss', by_user: @first.user) }
    travel_to(@start + 2.hours) { assert @task.trigger_transition(trigger: 'complete', by_user: @second.user) }

    generate_summaries

    assert_equal 1, summary(@first)['assessed_tasks']
    assert_equal 1, summary(@second)['assessed_tasks']
    assert_equal 0, summary(@first)['discussed_tasks']
  end

  def test_same_assessor_gets_one_credit_for_corrections_and_another_for_resubmission
    assess(@task, @first, @start, @start + 1.hour, TaskStatus.discuss)
    assess(@task, @first, @start, @start + 2.hours, TaskStatus.fix_and_resubmit)
    assess(@task, @first, @start + 1.day, @start + 2.days, TaskStatus.fix_and_resubmit)

    counts = WeeklySummaryAssessments.new(@unit, @week)
    assert_equal 2, counts.weekly_count(@first.user_id)
    assert_equal 0, counts.weekly_count(@second.user_id)
  end

  def test_only_assessments_in_the_requested_unit_and_week_count
    other_task = create(:task)
    other_task.project.unit.employ_staff(@first.user, Role.tutor)
    assess(other_task, @first, @start, @start + 1.hour, TaskStatus.complete)
    @task.task_submissions.create!(submission_time: @start)
    assess(@task, @first, @start - 1.day, @start - 1.hour, TaskStatus.discuss)
    assess(@task, @first, @start - 1.day, @start, TaskStatus.complete)
    assess(@task, @first, @start + 1.day, @week.end, TaskStatus.complete)

    counts = WeeklySummaryAssessments.new(@unit, @week)
    assert_equal 1, counts.weekly_count(@first.user_id)
  end

  def test_group_copies_count_once_per_assessor_and_attempt_even_with_different_timestamps
    group_set = create(:group_set, unit: @unit)
    group = create(:group, group_set: group_set)
    @unit.active_projects.each { |project| group.add_member(project) }
    definition = create(:task_definition, unit: @unit, group_set: group_set)
    submitter = @task.project.task_for_task_definition(definition)
    copies = submitter.ensured_group_submission.tasks.order(:id)
    assert_equal 2, copies.size

    copies.each_with_index do |task, index|
      submitted = @start + index.seconds
      assess(task, @first, submitted, @start + 1.hour, TaskStatus.discuss)
      assess(task, @second, submitted, @start + 2.hours, TaskStatus.fix_and_resubmit)
      assess(task, @first, submitted + 1.day, @start + 2.days, TaskStatus.complete)
    end

    counts = WeeklySummaryAssessments.new(@unit, @week)
    assert_equal 2, counts.weekly_count(@first.user_id)
    assert_equal 1, counts.weekly_count(@second.user_id)
  end

  def test_convenor_breakdown_counts_the_assessor_in_the_task_stream_and_respects_week_boundaries
    stream = create(:tutorial_stream, unit: @unit)
    @task.task_definition.update!(tutorial_stream: stream)
    @unit.tutorials.first.update!(tutorial_stream: stream, unit_role: @first)
    other = @unit.active_projects.last
    other.enrol_in(create(:tutorial, unit: @unit, unit_role: @second, tutorial_stream: stream, campus: other.campus))
    assess(@task, @second, @start - 12.hours, @start - 6.hours, TaskStatus.fix_and_resubmit)
    assess(@task, @second, @start - 2.hours, @start - 1.hour, TaskStatus.discuss)
    assess(@task, @second, @start - 2.hours, @start, TaskStatus.complete)
    assess(@task, @first, @start + 3.days, @week.end, TaskStatus.complete)

    generate_summaries

    rows = summary(@unit.main_convenor).fetch('tutorial_streams').first.fetch('tutors').index_by { |row| row['tutor_name'] }
    assert_equal [0, 0], rows.fetch(@first.user.name).values_at('weekly_assessments', 'total_assessments')
    assert_equal [1, 2], rows.fetch(@second.user.name).values_at('weekly_assessments', 'total_assessments')
    assert_equal 1, summary(@second)['assessed_tasks']
  end

  private

  def assess(task, role, submitted, assessed, status)
    task.task_submissions.create!(assessor: role.user, submission_time: submitted, assessment_time: assessed, outcome: status.name)
  end

  def generate_summaries
    recipients = [@first.user_id, @second.user_id, @unit.main_convenor.user_id]
    @unit.reload.create_weekly_summary_notifications({ week_start: @week.begin, week_end: @week.end }, recipient_ids: recipients)
  end

  def summary(role)
    Notification.find_by!(unit: @unit, recipient: role.user, kind: 'weekly_summary').weekly_summary_data
  end
end
