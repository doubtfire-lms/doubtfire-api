require 'test_helper'

class SkillEvidenceTest < ActiveSupport::TestCase
  def setup
    project = FactoryBot.create(:project)
    @task = project.task_for_task_definition(project.unit.task_definitions.first)
    @skill = Skill.create!(
      skill_framework: SkillFramework.create!(code: 'KITES', name: 'Kite Workshop', version: '1'),
      code: 'GLIDE',
      name: 'Kite Tuning'
    )
    @level_one = SkillLevel.create!(skill: @skill, name: 'Level 1', rank: 1)
    @level_two = SkillLevel.create!(skill: @skill, name: 'Level 2', rank: 2)
    @mapping = TaskDefinitionSkillMapping.create!(
      task_definition: @task.task_definition,
      skill: @skill,
      skill_level: @level_one
    )
  end

  def test_resubmission_keeps_the_previous_skill_claim_and_uses_the_new_mapping
    @task.record_skill_evidence!
    first = @task.skill_evidences.current.sole

    @mapping.update!(skill_level: @level_two)
    @task.record_skill_evidence!

    assert first.reload.superseded_at
    assert_equal @level_one, first.skill_level
    assert_equal @level_two, @task.skill_evidences.current.sole.skill_level
    assert_equal 2, @task.skill_evidences.count
  end

  def test_resubmission_without_mappings_supersedes_previous_evidence_and_leaves_nothing_to_endorse
    @task.create_submission_and_trigger_state_change(@task.student)
    original = @task.skill_evidences.current.sole
    @mapping.destroy!

    @task.create_submission_and_trigger_state_change(@task.student)
    @task.update!(task_status: TaskStatus.complete)

    assert_empty @task.skill_evidences.current
    assert_equal original, @task.skill_evidences.reload.sole
    assert original.reload.superseded_at
    assert_nil original.endorsed_at
  end

  def test_completion_without_resubmission_endorses_evidence_after_the_last_mapping_is_removed
    @task.create_submission_and_trigger_state_change(@task.student)
    original = @task.skill_evidences.current.sole
    @mapping.destroy!

    @task.update!(task_status: TaskStatus.complete)

    assert_equal original, @task.skill_evidences.current.sole
    assert original.reload.endorsed_at
  end

  def test_completion_endorses_the_submitted_snapshot_even_after_mapping_changes
    @task.record_skill_evidence!
    @mapping.update!(skill_level: @level_two)

    @task.update!(task_status: TaskStatus.complete)

    evidence = @task.skill_evidences.current.sole
    assert_equal @level_one, evidence.skill_level
    assert evidence.endorsed_at
  end

  def test_completion_ignores_mappings_added_after_an_unmapped_submission
    @mapping.destroy!
    @task.create_submission_and_trigger_state_change(@task.student)
    @task.task_definition.task_definition_skill_mappings.create!(skill: @skill, skill_level: @level_two)

    @task.update!(task_status: TaskStatus.complete)

    assert_empty @task.skill_evidences.reload
  end

  def test_completion_does_not_recreate_archived_evidence
    @task.record_skill_evidence!
    archived = @task.skill_evidences.current.sole
    archived.update!(archived_at: Time.zone.now)

    @task.update!(task_status: TaskStatus.complete)

    assert_equal archived, @task.skill_evidences.reload.sole
    assert_nil archived.reload.endorsed_at
    assert_nil archived.superseded_at
    assert_empty @task.skill_evidences.current
  end

  def test_completion_without_a_submission_does_not_create_evidence
    @task.update!(task_status: TaskStatus.complete)

    assert_empty @task.skill_evidences.reload
  end

  def test_resubmission_also_supersedes_archived_evidence
    @task.record_skill_evidence!
    archived = @task.skill_evidences.sole
    archived.update!(archived_at: Time.zone.now)

    @task.record_skill_evidence!

    assert archived.reload.superseded_at
    assert_equal 1, @task.skill_evidences.current.count
  end

  def test_reusing_a_need_help_upload_preserves_its_skill_snapshot
    @task.create_submission_and_trigger_state_change(@task.student)
    previous = @task.skill_evidences.current.sole
    @mapping.update!(skill_level: @level_two)

    assert @task.trigger_transition(trigger: 'need_help', by_user: @task.student)
    assert_equal previous, @task.skill_evidences.current.sole

    @task.create_submission_and_trigger_state_change(@task.student, true, nil, 'need_help')
    evidence = @task.skill_evidences.current.sole
    assert_equal @level_two, evidence.skill_level
    assert_equal @task.reload.file_uploaded_at, evidence.submitted_at
    assert_equal evidence.submitted_at, previous.reload.superseded_at
    assert_nil evidence.endorsed_at

    @mapping.update!(skill_level: @level_one)
    @task.stub(:has_pdf, true) do
      assert @task.reuse_existing_submission_for_feedback(@task.unit.main_convenor_user)
    end

    @task.update!(task_status: TaskStatus.complete)

    assert_equal evidence, @task.skill_evidences.current.sole
    assert evidence.reload.endorsed_at
  end

  def test_portfolio_upload_captures_the_mapping_at_submission_without_endorsing_it
    @task.task_definition.update!(assess_in_portfolio_only: true)
    @task.create_submission_and_trigger_state_change(@task.student, true, nil, 'assess_in_portfolio')
    @mapping.update!(skill_level: @level_two)

    assert_equal TaskStatus.assess_in_portfolio, @task.reload.task_status
    original = @task.skill_evidences.sole
    assert_equal @level_one, original.skill_level
    assert_equal @task.file_uploaded_at, original.submitted_at
    assert_nil original.endorsed_at

    @task.create_submission_and_trigger_state_change(@task.student, true, nil, 'assess_in_portfolio')

    assert original.reload.superseded_at
    assert_equal @level_one, original.skill_level
    assert_equal @level_two, @task.skill_evidences.current.sole.skill_level
    assert_equal 2, @task.skill_evidences.count
  end

  def test_portfolio_resubmission_without_mappings_supersedes_previous_evidence
    @task.task_definition.update!(assess_in_portfolio_only: true)
    @task.create_submission_and_trigger_state_change(@task.student, true, nil, 'assess_in_portfolio')
    original = @task.skill_evidences.current.sole
    @mapping.destroy!

    @task.create_submission_and_trigger_state_change(@task.student, true, nil, 'assess_in_portfolio')

    assert_empty @task.skill_evidences.current
    assert_equal @task.reload.file_uploaded_at, original.reload.superseded_at
  end

  def test_student_can_submit_portfolio_evidence_without_an_upload_requirement
    @task.task_definition.update!(assess_in_portfolio_only: true, upload_requirements: [])

    assert @task.trigger_transition(trigger: 'assess_in_portfolio', by_user: @task.student)
    @mapping.update!(skill_level: @level_two)
    assert @task.trigger_transition(trigger: 'assess_in_portfolio', by_user: @task.student)

    evidence = @task.skill_evidences.sole
    assert_equal @level_one, evidence.skill_level
    assert_nil evidence.endorsed_at
  end

  def test_tutor_moving_work_to_portfolio_preserves_the_original_submission
    @task.create_submission_and_trigger_state_change(@task.student)
    original = @task.skill_evidences.current.sole
    @mapping.update!(skill_level: @level_two)

    assert @task.trigger_transition(trigger: 'assess_in_portfolio', by_user: @task.unit.main_convenor_user)

    assert_equal original, @task.skill_evidences.sole
    assert_equal @level_one, original.reload.skill_level
    assert_nil original.superseded_at
    assert_nil original.endorsed_at
  end

  def test_group_upload_records_one_snapshot_per_member_on_each_submission
    group_set = FactoryBot.create(:group_set, unit: @task.unit)
    group = FactoryBot.create(:group, group_set: group_set)
    other = FactoryBot.create(:project, unit: @task.unit)
    group.add_member(@task.project)
    group.add_member(other)
    @task.task_definition.update!(group_set: group_set, target_date: 2.days.ago.to_date)
    @task.update!(extensions: 1)

    @task.create_submission_and_trigger_state_change(@task.student)

    submissions = [@task, other.matching_task(@task)].map do |task|
      assert_equal :ready_for_feedback, task.status
      assert_equal 1, task.extensions
      evidence = task.skill_evidences.sole
      assert_equal @level_one, evidence.skill_level
      assert_nil evidence.superseded_at
      [task, evidence]
    end

    @mapping.update!(skill_level: @level_two)
    @task.create_submission_and_trigger_state_change(@task.student, test_submission: true)

    submissions.each do |task, original|
      assert_equal original, task.skill_evidences.reload.sole
      assert_nil original.reload.superseded_at
    end

    @task.create_submission_and_trigger_state_change(@task.student)

    submissions.each do |task, original|
      assert_equal 2, task.skill_evidences.count
      assert original.reload.superseded_at
      assert_equal @level_two, task.skill_evidences.current.sole.skill_level
    end
  end

  def test_group_portfolio_upload_records_one_snapshot_per_member
    group_set = FactoryBot.create(:group_set, unit: @task.unit)
    group = FactoryBot.create(:group, group_set: group_set)
    other = FactoryBot.create(:project, unit: @task.unit)
    group.add_member(@task.project)
    group.add_member(other)
    @task.task_definition.update!(assess_in_portfolio_only: true, group_set: group_set)

    @task.create_submission_and_trigger_state_change(@task.student, true, nil, 'assess_in_portfolio')

    [@task, other.matching_task(@task)].each do |task|
      evidence = task.skill_evidences.sole
      assert_equal @level_one, evidence.skill_level
      assert_nil evidence.endorsed_at
    end
  end
end
