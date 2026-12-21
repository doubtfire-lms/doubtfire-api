require 'test_helper'

class LearningModulesApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  def test_convenor_can_create_a_module_and_another_convenor_can_import_it
    module_convenor = FactoryBot.create(:user, :convenor)
    project = create_teaching_project
    unit = project.unit
    student = project.student
    add_auth_header_for(user: module_convenor)

    post_json '/api/units', { unit: { name: 'Git basics', code: 'GIT', learning_module: true } }
    assert_equal 201, last_response.status, last_response.body
    assert last_response_body['learning_module']
    assert_nil last_response_body['teaching_period_id']
    assert_nil last_response_body['start_date']
    module_id = last_response_body['id']
    module_unit = Unit.find(module_id)
    assert_raises(ActiveRecord::RecordInvalid) { module_unit.enrol_student(student, project.campus) }

    first = create_definition_via_api(module_id, 'Intro to Git', 'GIT1')
    second = create_definition_via_api(module_id, 'Learning about merges', 'GIT2')

    prerequisites_url = "/api/units/#{module_id}/task_definitions/#{second}/prerequisites"
    post_json prerequisites_url, { prerequisite_id: first }
    assert_equal 201, last_response.status, last_response.body
    requirement_id = last_response_body['id']
    put_json "#{prerequisites_url}/#{requirement_id}", { task_status_required: 'ready_for_feedback' }
    assert_equal 200, last_response.status, last_response.body

    add_auth_header_for(user: unit.main_convenor_user)
    get '/api/learning_modules'
    assert_equal 200, last_response.status, last_response.body
    assert_equal 'GIT', last_response_body.find { |entry| entry['id'] == module_id }.fetch('code')
    post_json "/api/units/#{unit.id}/module_task_definitions/#{second}", placement_settings
    assert_equal 201, last_response.status, last_response.body

    placements = unit.task_definitions.where(module_task_definition_id: [first, second])
    assert_equal 2, placements.count
    assert(placements.all? { |placement| placement.target_grade == 1 && placement.group_set_id.nil? })
    assert_not project.tasks.where(task_definition_id: placements.select(:id)).exists?
    assert_not module_unit.projects.exists?(user: student)
    jobs = BackfillModuleTasksJob.jobs.pluck('args')
    assert_equal placements.map { |placement| [unit.id, [placement.id], placement.module_task_definition_id] }.sort, jobs.sort
    BackfillModuleTasksJob.drain
    BackfillModuleTasksJob.new.perform(unit.id, placements.ids)
    assert_not project.tasks.where(task_definition_id: placements.select(:id)).exists?
    assert_not module_unit.projects.exists?(user: student)

    dependent = placements.find_by!(module_task_definition_id: second)
    prerequisite = dependent.task_prerequisites.sole
    assert_equal first, prerequisite.prerequisite.module_task_definition_id
    assert_equal TaskStatus.ready_for_feedback.id, prerequisite.task_status_id

    delete_json "/api/units/#{unit.id}/task_definitions/#{prerequisite.prerequisite_id}"
    assert_equal 403, last_response.status, last_response.body
    assert TaskDefinition.exists?(prerequisite.prerequisite_id)

    add_auth_header_for(user: module_convenor)
    put_json "#{prerequisites_url}/#{requirement_id}", { task_status_required: 'complete' }
    assert_equal 200, last_response.status, last_response.body
    assert_equal TaskStatus.complete.id, prerequisite.reload.task_status_id

    put_json "/api/units/#{module_id}/task_definitions/#{second}", { task_def: { name: 'Git merges' } }
    assert_equal 200, last_response.status, last_response.body
    assert_equal 'Git merges', dependent.reload.name
    assert_equal 1, dependent.target_grade
  end

  def test_teaching_unit_convenor_can_only_add_local_tasks_as_prerequisites
    unit = create_empty_unit
    placement = place_module_task(unit, create_module_task)
    local = FactoryBot.create(:task_definition, unit: unit, abbreviation: 'LAB', target_grade: 1, outcome_count: 0)
    dependent = FactoryBot.create(:task_definition, unit: unit, abbreviation: 'REPORT', target_grade: 1, outcome_count: 0)
    url = "/api/units/#{unit.id}/task_definitions/#{dependent.id}/prerequisites"
    add_auth_header_for(user: unit.main_convenor_user)

    post_json url, { prerequisite_id: placement.id }
    assert_equal 400, last_response.status, last_response.body
    assert_includes last_response_body.fetch('error'), 'Module tasks cannot be prerequisites'
    assert_empty dependent.task_prerequisites

    post_json url, { prerequisite_id: local.id }
    assert_equal 201, last_response.status, last_response.body
    assert_equal local, dependent.task_prerequisites.reload.sole.prerequisite
  end

  def test_module_skill_mappings_are_editable_only_on_the_source_and_shared_by_all_placements
    definition = create_module_task
    convenor = FactoryBot.create(:user, :convenor)
    definition.unit.employ_staff(convenor, Role.convenor)
    first, second = Array.new(2) { place_module_task(create_empty_unit, definition) }
    base, higher = module_skill_levels
    source_url = "/api/units/#{definition.unit_id}/task_definitions/#{definition.id}/skill_mappings"
    placement_url = "/api/units/#{first.unit_id}/task_definitions/#{first.id}/skill_mappings"

    add_auth_header_for(user: convenor)
    put_json source_url, { skill_level_ids: [base.id] }
    assert_equal 200, last_response.status, last_response.body
    assert_equal [base.id], last_response_body.pluck('id')

    add_auth_header_for(user: first.unit.main_convenor_user)
    get placement_url
    assert_equal 200, last_response.status, last_response.body
    assert_equal base.skill.name, last_response_body.sole.fetch('skill_name')
    assert_equal base.id, last_response_body.sole.fetch('id')

    [[higher.id], []].each do |ids|
      put_json placement_url, { skill_level_ids: ids }
      assert_equal 403, last_response.status, last_response.body
    end
    assert_equal base, definition.task_definition_skill_mappings.reload.sole.skill_level
    assert_not first.task_definition_skill_mappings.build(skill: higher.skill, skill_level: higher).valid?

    add_auth_header_for(user: convenor)
    put_json source_url, { skill_level_ids: [higher.id] }
    assert_equal 200, last_response.status, last_response.body
    [first, second].each do |placement|
      assert_empty placement.reload.task_definition_skill_mappings
      assert_equal higher, placement.effective_skill_mappings.sole.skill_level
    end

    put_json source_url, { skill_level_ids: [] }
    assert_equal 200, last_response.status, last_response.body
    assert_empty first.reload.effective_skill_mappings
  end

  def test_module_skills_in_claim_options_and_progress_preserve_the_submitted_level_until_resubmission
    definition = create_module_task(upload_requirements: [{ 'key' => 'file0', 'name' => 'Answer', 'type' => 'document' }])
    base, higher = module_skill_levels
    mapping = definition.task_definition_skill_mappings.create!(skill: base.skill, skill_level: base)
    project = create_teaching_project
    placement = place_module_task(project.unit, definition)
    placement.update!(allow_student_skill_selection: true)
    path = "/api/projects/#{project.id}/task_def_id/#{placement.id}"
    add_auth_header_for(user: project.student)

    get "#{path}/skill_claim_options"
    assert_equal 200, last_response.status, last_response.body
    assert_equal [base.id], last_response_body.fetch('mappings').pluck('id')
    assert_includes last_response_body.fetch('unit_skill_ids'), base.skill_id
    assert_not_includes last_response_body.fetch('allowed_level_ids'), base.id
    assert_includes last_response_body.fetch('allowed_level_ids'), higher.id

    task = project.task_for_task_definition(placement)
    task.create_submission_and_trigger_state_change(project.student)
    original = task.module_task.skill_evidences.current.sole
    assert_equal base, original.skill_level
    assert_empty task.skill_evidences
    mapping.update!(skill_level: higher)

    get "#{path}/submission_details"
    assert_equal 200, last_response.status, last_response.body
    details = last_response_body.fetch('skill_progress')
    get "/api/projects/#{project.id}/skill_progress"
    assert_equal 200, last_response.status, last_response.body
    [details, last_response_body.fetch('tasks').sole].each do |progress|
      assert_equal placement.id, progress.fetch('task_definition_id')
      assert_equal [higher.id], progress.fetch('skills').pluck('id')
      assert_equal [base.id], progress.fetch('evidence').pluck('id')
    end

    task.create_submission_and_trigger_state_change(project.student)
    assert original.reload.superseded_at
    assert_equal higher, task.module_task.skill_evidences.current.sole.skill_level
  end

  def test_one_module_claim_can_be_reviewed_in_another_unit_and_awarded_once
    first, second, base, higher = module_tasks_with_claim
    shared = first.module_task
    claim = shared.skill_evidences.current.sole
    assert_equal higher, claim.skill_level
    assert_empty first.skill_evidences
    assert_empty second.skill_evidences
    assert_equal [base.id, higher.id].sort, shared.skill_evidences.pluck(:skill_level_id).sort
    first_path = "/api/projects/#{first.project_id}/task_def_id/#{first.task_definition_id}"
    second_path = "/api/projects/#{second.project_id}/task_def_id/#{second.task_definition_id}"

    add_auth_header_for(user: first.student)
    get "#{first_path}/skill_claim_options"
    assert_equal higher.id, last_response_body.fetch('previous_claims').sole.fetch('skill_level_id')
    get "#{second_path}/skill_claim_options"
    assert_equal 403, last_response.status
    put_json "#{second_path}/skill_claim_review", { claim_ids: [claim.id] }
    assert_equal 403, last_response.status

    reviewer = second.unit.main_convenor_user
    add_auth_header_for(user: reviewer)
    get "#{second_path}/submission_details"
    assert_equal 200, last_response.status, last_response.body
    assert last_response_body.fetch('can_review_skill_claims')
    assert_equal claim.id, last_response_body.fetch('skill_claims').sole.fetch('id')
    put_json second_path, { trigger: 'complete' }
    assert_equal 403, last_response.status
    assert_match(/review the student-selected skills/, last_response_body.fetch('error'))
    put_json "#{second_path}/skill_claim_review", { claim_ids: [claim.id] }
    assert_equal 200, last_response.status, last_response.body
    assert_equal reviewer, claim.reload.verified_by
    assert_nil claim.endorsed_at

    tutor = first.unit.main_convenor_user
    add_auth_header_for(user: tutor)
    first.add_text_comment(tutor, 'Your merge preserves both changes.')
    put_json first_path, { trigger: 'complete' }
    assert_equal 200, last_response.status, last_response.body
    assert_equal claim, shared.skill_evidences.current.endorsed.sole
    assert_equal reviewer, claim.reload.verified_by
  end

  def test_shared_skill_progress_keeps_the_teaching_task_identity_and_counts_the_award_once
    first, second, _base, higher = module_tasks_with_claim
    shared = first.module_task
    claim = shared.skill_evidences.current.sole
    first.verify_skill_claims!(first.unit.main_convenor_user, [claim.id])
    assert second.trigger_transition(trigger: 'complete', by_user: second.unit.main_convenor_user)
    add_auth_header_for(user: first.student)
    [first, second, shared].each do |task|
      get "/api/projects/#{task.project_id}/task_def_id/#{task.task_definition_id}/submission_details"
      assert_equal 200, last_response.status, last_response.body
      assert_equal claim.id, last_response_body.fetch('skill_claims').sole.fetch('id')
      assert last_response_body.fetch('skill_claims').sole.fetch('verified_at')
      assert_module_skill_progress(last_response_body.fetch('skill_progress'), task, claim)
      next if task == shared

      get "/api/projects/#{task.project_id}/skill_progress"
      assert_equal 200, last_response.status, last_response.body
      assert_module_skill_progress(last_response_body.fetch('tasks').sole, task, claim)
    end

    get "/api/users/#{first.project.user_id}/skill_progress"
    assert_equal 200, last_response.status, last_response.body
    units = last_response_body.fetch('units')
    assert_equal [first.project_id, second.project_id].sort, units.pluck('project_id').sort
    expected = { 'skill_level_id' => higher.id, 'submitted' => 1, 'endorsed' => 1 }
    units.each { |unit| assert_equal expected, unit.fetch('evidence').sole }
    assert_equal expected, last_response_body.fetch('totals').sole
  end

  def test_inactive_unit_keeps_its_mark_and_claim_until_reactivated
    first, second, base, higher = module_tasks_with_claim
    assert first.trigger_transition(trigger: 'fix', by_user: first.unit.main_convenor_user)
    fields = %w[submission_date file_uploaded_at assessment_date times_assessed completion_date quality_pts]
    original = first.reload.attributes.slice(*fields)
    first.unit.update!(active: false)

    second.reload.create_submission_and_trigger_state_change(second.student)
    assert second.trigger_transition(trigger: 'complete', by_user: second.unit.main_convenor_user)
    assert first.reload.fix_and_resubmit?
    assert_equal original, first.attributes.slice(*fields)
    frozen_claim = first.effective_skill_evidences.current.sole
    assert_equal higher, frozen_claim.skill_level
    assert_nil frozen_claim.endorsed_at
    shared = first.module_task
    assert shared.complete?
    award = shared.skill_evidences.current.endorsed.sole
    assert_equal base, award.skill_level
    assert_equal award, second.effective_skill_evidences.current.sole

    path = "/api/projects/#{first.project_id}/task_def_id/#{first.task_definition_id}"
    add_auth_header_for(user: first.student)
    get "#{path}/submission_details"
    assert_equal 200, last_response.status, last_response.body
    assert last_response_body.fetch('historical_module_task')
    assert_equal frozen_claim.id, last_response_body.fetch('skill_claims').sole.fetch('id')
    get "/api/projects/#{first.project_id}/skill_progress"
    assert_equal frozen_claim.id, last_response_body.fetch('tasks').sole.fetch('evidence').sole.fetch('evidence_id')
    get "/api/users/#{first.project.user_id}/skill_progress"
    units = last_response_body.fetch('units').index_by { |row| row.fetch('project_id') }
    assert_equal higher.id, units.fetch(first.project_id).fetch('evidence').sole.fetch('skill_level_id')
    assert_equal base.id, units.fetch(second.project_id).fetch('evidence').sole.fetch('skill_level_id')

    post "#{path}/submission", { file0: submission_pdf, trigger: 'ready_for_feedback' }
    assert_equal 403, last_response.status, last_response.body
    add_auth_header_for(user: first.unit.main_convenor_user)
    put_json path, { trigger: 'complete' }
    assert_equal 403, last_response.status, last_response.body
    assert first.reload.fix_and_resubmit?

    first.unit.update!(active: true)
    assert first.reload.complete?
    assert_equal shared.reload.attributes.slice(*fields), first.attributes.slice(*fields)
    assert_nil first.module_progress_frozen_at
    assert_empty first.skill_evidences
    assert_equal award, first.effective_skill_evidences.current.sole
  end

  def test_skill_sign_off_after_withdrawal_waits_for_re_enrolment_to_sync
    first, second, _base, higher = module_tasks_with_claim
    claim = first.effective_skill_evidences.current.sole
    first.project.update!(enrolled: false)
    reviewer = second.unit.main_convenor_user
    second.verify_skill_claims!(reviewer, [claim.id])
    historical = first.reload.effective_skill_evidences.current.sole
    assert_equal higher, historical.skill_level
    assert_nil historical.verified_at
    assert_nil historical.verified_by_id
    assert_not first.can_review_skill_claims?(first.unit.main_convenor_user)

    assert second.trigger_transition(trigger: 'complete', by_user: reviewer)
    assert first.reload.ready_for_feedback?
    assert_nil historical.reload.endorsed_at
    first.unit.enrol_student(first.student, first.project.campus)
    assert first.reload.complete?
    assert_empty first.skill_evidences
    assert_equal claim, first.effective_skill_evidences.current.endorsed.sole
    assert_equal reviewer, claim.reload.verified_by
  end

  def test_period_expiry_preserves_time_exceeded_and_empty_evidence_until_extended
    first = create_teaching_project
    period = FactoryBot.create(:teaching_period, start_date: first.unit.start_date, end_date: first.unit.end_date)
    first.unit.update!(teaching_period: period, mark_late_submissions_as_assess_in_portfolio: false)
    second = create_teaching_project(first.student)
    definition = create_module_task
    overdue = placement_settings(target_date: Date.current - 3.days, due_date: Date.current - 3.days)
    placement = place_module_task(first.unit, definition, settings: overdue)
    other = place_module_task(second.unit, definition)
    past = first.task_for_task_definition(placement)
    assert past.trigger_transition(trigger: 'ready_for_feedback', by_user: first.student)
    assert_equal TaskStatus.time_exceeded, past.reload.task_status
    base = module_skill_levels.first
    definition.task_definition_skill_mappings.create!(skill: base.skill, skill_level: base)

    travel_to(period.active_until + 1.day) do
      current = second.task_for_task_definition(other)
      current.create_submission_and_trigger_state_change(second.student)
      current.apply_overseer_status!(TaskStatus.complete)
      assert_equal TaskStatus.time_exceeded, past.reload.task_status
      assert past.module_progress_frozen_at
      assert_empty past.effective_skill_evidences.current
      assert_equal base, current.effective_skill_evidences.current.endorsed.sole.skill_level

      period.update!(active_until: 2.days.from_now)
      assert past.reload.complete?
      assert_equal base, past.effective_skill_evidences.current.endorsed.sole.skill_level
    end
  end

  def test_archived_unit_keeps_its_award_when_a_tutor_reviews_a_completed_module_task
    first, second, base, higher = module_tasks_with_claim
    first.apply_overseer_status!(TaskStatus.complete)
    first.unit.update!(archived: true)
    claim = second.reload.effective_skill_evidences.current.unverified.sole
    second.verify_skill_claims!(second.unit.main_convenor_user, [claim.id])
    assert_equal base, first.reload.effective_skill_evidences.current.endorsed.sole.skill_level
    assert_equal higher, first.effective_skill_evidences.current.unverified.sole.skill_level
    assert_equal higher, second.effective_skill_evidences.current.endorsed.sole.skill_level

    add_auth_header_for(user: first.student)
    get "/api/users/#{first.project.user_id}/skill_progress"
    counts = last_response_body.fetch('totals').index_by { |row| row.fetch('skill_level_id') }
    assert_equal 1, counts.fetch(higher.id).fetch('submitted')
    assert_equal 1, counts.fetch(higher.id).fetch('endorsed')

    first.project.update!(enrolled: false)
    first.unit.update!(archived: false)
    assert_equal base, first.reload.effective_skill_evidences.current.endorsed.sole.skill_level
    first.project.update!(enrolled: true)
    assert_equal claim, first.reload.effective_skill_evidences.current.endorsed.sole
  end

  def test_reopening_a_unit_backfills_work_started_elsewhere_while_it_was_closed
    first = create_teaching_project
    second = create_teaching_project(first.student)
    definition = create_module_task
    placement = place_module_task(first.unit, definition)
    other = place_module_task(second.unit, definition)
    first.unit.update!(active: false)
    current = second.task_for_task_definition(other)
    current.update!(task_status: TaskStatus.complete, completion_date: Date.current)
    BackfillModuleTasksJob.drain
    assert_empty first.tasks
    add_auth_header_for(user: first.student)
    post "/api/projects/#{first.id}/task_def_id/#{placement.id}/module_task"
    assert_equal 403, last_response.status, last_response.body
    assert_not first.tasks.exists?

    first.unit.update!(active: true)
    BackfillModuleTasksJob.drain
    linked = first.tasks.find_by!(task_definition: placement)
    assert_equal current.module_task_id, linked.module_task_id
    assert linked.complete?
  end

  def test_queued_overseer_mark_skips_closed_unit_and_reconciliation_can_resume_it
    first, second, base, = module_tasks_with_claim
    first.unit.update!(active: false)
    first.apply_overseer_status!(TaskStatus.complete)
    assert first.reload.ready_for_feedback?
    assert_empty first.effective_skill_evidences.current.endorsed
    assert first.module_task.complete?
    assert second.reload.complete?
    award = second.effective_skill_evidences.current.endorsed.sole
    assert_equal base, award.skill_level

    # Simulate an interruption between the unit commit and the resync callback.
    first.unit.stub(:resume_module_progress, nil) { first.unit.update!(active: true) }
    assert first.reload.module_progress_frozen_at
    ReconcileModuleTaskLinksJob.new.perform
    assert first.reload.complete?
    assert_equal award, first.effective_skill_evidences.current.endorsed.sole
    assert_empty first.skill_evidences
  end

  def test_submitting_through_another_placement_replaces_the_shared_snapshot
    first, second, base, higher = module_tasks_with_claim
    original = first.effective_skill_evidences.current.sole
    second.task_definition.update!(allow_student_skill_selection: true)
    path = "/api/projects/#{second.project_id}/task_def_id/#{second.task_definition_id}"
    add_auth_header_for(user: second.student)
    get "#{path}/skill_claim_options"
    assert_equal higher.id, last_response_body.fetch('previous_claims').sole.fetch('skill_level_id')

    second.create_submission_and_trigger_state_change(second.student)
    assert original.reload.superseded_at
    assert_equal base, first.effective_skill_evidences.current.sole.skill_level
    assert_equal first.effective_skill_evidences.current.ids, second.effective_skill_evidences.current.ids
    assert_raises(SkillEvidence::InvalidClaim) do
      first.verify_skill_claims!(first.unit.main_convenor_user, [original.id])
    end
  end

  def test_module_batch_completion_and_later_review_update_one_shared_award
    first, second, base, higher = module_tasks_with_claim
    second.apply_batch_feedback!(by_user: second.unit.main_convenor_user, status: TaskStatus.complete, grade: nil, quality: 0, comment: '')
    assert first.reload.complete?
    assert_equal base, first.effective_skill_evidences.current.endorsed.sole.skill_level
    pending = first.effective_skill_evidences.current.unverified.sole
    assert_equal higher, pending.skill_level

    first.verify_skill_claims!(first.unit.main_convenor_user, [pending.id])
    assert_equal pending, second.effective_skill_evidences.current.endorsed.sole
    assert_empty second.effective_skill_evidences.current.unverified
    assert_empty first.skill_evidences
    assert_empty second.skill_evidences
  end

  def test_passing_overseer_completes_shared_work_before_a_tutor_reviews_the_claim
    first, second, base, higher = module_tasks_with_claim
    claim = first.effective_skill_evidences.current.unverified.sole
    source = first.task_definition.module_task_definition
    step = source.overseer_steps.create!(name: 'Merge check', display_name: 'Merge check', step_type: 'status_check',
                                         halt_on_success: true, status_on_success_id: TaskStatus.complete.id)
    source.task_definition_skill_mappings.destroy_all

    assessment = run_module_overseer_step(first, step, pass: true)
    assert assessment.passed?
    assert_equal 'complete', assessment.result_task_status
    assert first.local_comments.exists?(user: User.system, source: 'overseer_passed', task_status_id: TaskStatus.complete.id)

    assert first.reload.complete?
    assert second.reload.complete?
    assert first.module_task.complete?
    assert_equal base, first.effective_skill_evidences.current.endorsed.sole.skill_level
    assert_nil claim.reload.verified_by_id
    assert_nil claim.verified_at
    assert_nil claim.endorsed_at

    add_auth_header_for(user: first.student)
    get "/api/projects/#{first.project_id}/task_def_id/#{first.task_definition_id}/submission_details"
    assert_equal 200, last_response.status, last_response.body
    assert_equal claim.id, last_response_body.fetch('skill_claims').sole.fetch('id')
    assert_nil last_response_body.fetch('skill_claims').sole.fetch('endorsed_at')

    add_auth_header_for(user: second.unit.main_convenor_user)
    put_json "/api/projects/#{second.project_id}/task_def_id/#{second.task_definition_id}/skill_claim_review", { claim_ids: [claim.id] }
    assert_equal 200, last_response.status, last_response.body
    assert_equal higher, first.effective_skill_evidences.current.endorsed.sole.skill_level
    assert_equal second.unit.main_convenor_user, claim.reload.verified_by
    assert first.reload.complete?
  end

  def test_failed_overseer_can_request_discussion_without_signing_off_claims
    first, second = module_tasks_with_claim
    step = first.task_definition.module_task_definition.overseer_steps.create!(
      name: 'History check', display_name: 'History check', step_type: 'status_check',
      halt_on_failure: true, status_on_failure_id: TaskStatus.discuss.id
    )
    assessment = run_module_overseer_step(first, step, pass: false)
    assert assessment.failed?
    assert_equal 'discuss', assessment.result_task_status
    assert_equal %w[SystemComment TaskStatusComment], first.local_comments.where(user: User.system, source: 'overseer_failed').order(:id).pluck(:type)
    assert_equal assessment.latest_assessment_comment.id, first.local_comments.find_by!(type: 'SystemComment', source: 'overseer_failed').reply_to_id
    assert_equal ['overseer_failed'], Notification.where(task: first, recipient: first.student).unread.pluck(:kind)
    assert_equal TaskStatus.discuss, second.reload.task_status
    assert_empty second.effective_skill_evidences.current.endorsed
    assert_equal 1, second.effective_skill_evidences.current.unverified.count
    assert_not second.update(task_status: TaskStatus.complete)
    assert_includes second.errors[:base], 'You must review the student-selected skills first.'
  end

  def test_removing_and_reimporting_the_only_placement_preserves_the_shared_skill_award
    project = create_teaching_project
    definition = create_module_task
    level = module_skill_levels.first
    definition.task_definition_skill_mappings.create!(skill: level.skill, skill_level: level)
    placement = place_module_task(project.unit, definition)
    BackfillModuleTasksJob.drain
    task = project.task_for_task_definition(placement)
    tutor = project.unit.main_convenor_user
    assert task.trigger_transition(trigger: 'ready_for_feedback', by_user: project.student)
    assert task.trigger_transition(trigger: 'complete', by_user: tutor)
    award = task.module_task.skill_evidences.current.endorsed.sole

    add_auth_header_for(user: tutor)
    delete_json "/api/units/#{project.unit_id}/task_definitions/#{placement.id}"
    assert_equal 200, last_response.status, last_response.body
    assert_not Task.exists?(task.id)
    assert award.reload.endorsed_at

    replacement = place_module_task(project.unit, definition)
    BackfillModuleTasksJob.drain
    linked = project.tasks.find_by!(task_definition: replacement)
    assert_equal award, linked.effective_skill_evidences.current.endorsed.sole
    assert_empty linked.skill_evidences
  end

  def test_batch_completion_does_not_apply_new_module_skills_to_an_earlier_unmapped_submission
    project = create_teaching_project
    definition = create_module_task
    placement = place_module_task(project.unit, definition)
    task = project.task_for_task_definition(placement)
    assert task.trigger_transition(trigger: 'ready_for_feedback', by_user: project.student)
    assert_empty task.effective_skill_evidences

    level = module_skill_levels.first
    definition.task_definition_skill_mappings.create!(skill: level.skill, skill_level: level)
    task.apply_batch_feedback!(by_user: project.unit.main_convenor_user, status: TaskStatus.complete, grade: nil, quality: 0, comment: '')

    assert task.reload.complete?
    assert_empty task.effective_skill_evidences
  end

  def test_assess_in_portfolio_only_is_rejected_for_module_tasks_and_their_placements
    definition = create_module_task
    unit = create_empty_unit
    placement = place_module_task(unit, definition)
    convenor = unit.main_convenor_user
    definition.unit.employ_staff(convenor, Role.convenor)
    add_auth_header_for(user: convenor)

    [definition, placement].each do |task|
      put_json "/api/units/#{task.unit_id}/task_definitions/#{task.id}", { task_def: { assess_in_portfolio_only: true } }
      assert_equal 400, last_response.status, last_response.body
      assert_includes last_response_body.fetch('error'), 'cannot be enabled for learning module tasks'
      assert_not task.reload.assess_in_portfolio_only?
    end

    local = FactoryBot.create(:task_definition, unit: unit, outcome_count: 0)
    put_json "/api/units/#{unit.id}/task_definitions/#{local.id}", { task_def: { assess_in_portfolio_only: true } }
    assert_equal 200, last_response.status, last_response.body
    assert local.reload.assess_in_portfolio_only?
  end

  def test_assess_in_portfolio_only_is_rejected_on_module_creation_and_placement_csv_update
    definition = create_module_task
    other = definition.unit.task_definitions.build(name: 'Review branches', abbreviation: 'GIT2', assess_in_portfolio_only: true)
    assert_not other.save
    assert_includes other.errors[:assess_in_portfolio_only], 'cannot be enabled for learning module tasks'

    placement = place_module_task(create_empty_unit, definition)
    rows = CSV.parse(placement.unit.task_definitions_csv, headers: true)
    rows[0]['assess_in_portfolio_only'] = 'Yes'
    result = import_task_csv(placement.unit, rows.to_csv)
    assert_includes result[:errors].sole[:message], 'cannot be enabled for learning module tasks'
    assert_not placement.reload.assess_in_portfolio_only?
  end

  def test_teaching_unit_csv_keeps_module_links_local_settings_and_shared_progress
    original = create_teaching_project(target_grade: 1)
    destination = create_teaching_project(original.student, target_grade: 1)
    source = create_module_task(description: 'Create a commit.', upload_requirements: [{ 'key' => 'file0', 'name' => 'Answer', 'type' => 'document' }])
    prompt = source.discussion_prompts.create!(content: 'Explain your commit.', priority: 2)
    placement = place_module_task(original.unit, source)
    placement.update!(weighting: 7, allow_student_skill_selection: true, submission_opens_on: original.unit.start_date.to_date + 1.week)
    placement.grade_due_dates.create!(target_grade: 2, target_due_date: original.unit.start_date + 4.weeks)
    task = original.task_for_task_definition(placement)
    task.update!(task_status: TaskStatus.complete)
    local = FactoryBot.create(:task_definition, unit: original.unit, abbreviation: 'LOCAL', outcome_count: 0)

    rows = CSV.parse(original.unit.task_definitions_csv, headers: true)
    row = rows.find { |entry| entry['abbreviation'] == placement.abbreviation }
    assert_equal source.unit_id.to_s, row['module_unit_id']
    assert_equal source.id.to_s, row['module_task_definition_id']
    row['description'] = 'Outdated content'
    row['discussion_prompts'] = '[]'
    row['upload_requirements'] = '[]'
    result = import_task_csv(destination.unit, rows.to_csv)
    assert_empty result[:errors], result
    assert_nil destination.unit.task_definitions.find_by!(abbreviation: local.abbreviation).module_task_definition_id
    imported = destination.unit.task_definitions.find_by!(module_task_definition: source)
    assert_equal placement.weighting, imported.weighting
    assert_equal placement.target_grade, imported.target_grade
    assert_equal destination.unit.start_date.to_date + 1.week, imported.submission_opens_on
    assert_equal destination.unit.start_date.to_date + 4.weeks, imported.grade_due_dates.sole.target_due_date.to_date
    assert_predicate imported, :allow_student_skill_selection?
    assert_equal source.upload_requirements, imported.upload_requirements
    assert_equal source.description, imported.description
    assert_empty imported.discussion_prompts
    assert_equal prompt, imported.effective_discussion_prompts.sole
    BackfillModuleTasksJob.drain
    linked = destination.tasks.find_by!(task_definition: imported)
    assert_equal task.module_task_id, linked.module_task_id
    assert_equal TaskStatus.complete, linked.task_status

    row['weighting'] = '9'
    assert_empty import_task_csv(destination.unit, rows.to_csv)[:errors]
    assert_equal 9, imported.reload.weighting
    assert_equal 2, destination.unit.task_definitions.count
    assert_equal 7, placement.reload.weighting
  end

  def test_csv_import_resolves_module_prerequisites_even_when_the_dependent_row_comes_first
    prerequisite = create_module_task
    dependent = create_dependent_module_task(prerequisite, TaskStatus.discuss)
    original = create_empty_unit
    activity = FactoryBot.create(:activity_type)
    original.add_tutorial_stream('Workshop', 'WS', activity)
    placement = place_module_task(original, dependent)
    required = placement.task_prerequisites.sole.prerequisite
    required.update!(weighting: 8)
    rows = CSV.parse(TaskDefinition.to_csv(original, [placement, required]), headers: true)
    rows[0]['task_prerequisites'] = '[]'

    destination = create_empty_unit
    destination.add_tutorial_stream('Lab', 'LAB', activity)
    workshop = destination.add_tutorial_stream('Workshop', 'WS', activity)
    result = import_task_csv(destination, rows.to_csv)
    assert_empty result[:errors], result
    assert_equal 2, destination.task_definitions.count
    imported = destination.task_definitions.find_by!(module_task_definition: dependent)
    assert_equal workshop, imported.tutorial_stream
    requirement = imported.task_prerequisites.sole
    assert_equal TaskStatus.discuss.id, requirement.task_status_id
    assert_equal prerequisite, requirement.prerequisite.module_task_definition
    assert_equal 8, requirement.prerequisite.weighting
  end

  def test_module_csv_uses_the_destination_defaults_and_cannot_be_uploaded_into_a_module
    source = create_module_task
    dependent = create_dependent_module_task(source, TaskStatus.complete)
    destination = create_empty_unit
    convenor = destination.main_convenor_user
    source.unit.employ_staff(convenor, Role.convenor)
    add_auth_header_for(user: convenor)
    get '/api/csv/task_definitions', { unit_id: source.unit_id }
    assert_equal 200, last_response.status, last_response.body
    csv = last_response.body
    Tempfile.create(['module-tasks', '.csv']) do |file|
      file.write(csv)
      file.flush
      post '/api/csv/task_definitions', { unit_id: destination.id, file: Rack::Test::UploadedFile.new(file.path, 'text/csv') }
      assert_equal 201, last_response.status, last_response.body
      assert_empty last_response_body.fetch('errors')
      imported = destination.task_definitions.find_by!(module_task_definition: dependent)
      assert_equal destination.start_date.to_date, imported.start_date.to_date
      assert_equal destination.end_date.to_date, imported.target_date.to_date
      assert_equal destination.grade_values.first, imported.target_grade
      assert_equal source, imported.task_prerequisites.sole.prerequisite.module_task_definition

      post '/api/csv/task_definitions', { unit_id: source.unit_id, file: Rack::Test::UploadedFile.new(file.path, 'text/csv') }
      assert_equal 422, last_response.status, last_response.body
      assert_equal source, dependent.task_prerequisites.reload.sole.prerequisite
    end
  end

  def test_csv_import_never_converts_a_conflicting_task_or_falls_back_to_a_standalone_copy
    source = create_module_task
    placement = place_module_task(create_empty_unit, source)
    rows = CSV.parse(placement.unit.task_definitions_csv, headers: true)
    destination = create_empty_unit
    local = FactoryBot.create(:task_definition, unit: destination, abbreviation: source.abbreviation, target_grade: 1, outcome_count: 0)
    required = FactoryBot.create(:task_definition, unit: destination, target_grade: 0, outcome_count: 0)
    requirement = local.task_prerequisites.create!(prerequisite: required, task_status_id: TaskStatus.complete.id)
    result = import_task_csv(destination, rows.to_csv)
    assert_equal 1, result[:errors].size
    assert_nil local.reload.module_task_definition_id
    assert_equal requirement, local.task_prerequisites.sole

    empty = create_empty_unit
    ["#{source.id}invalid", local.id, placement.id, -1].each do |invalid_id|
      rows[0]['module_task_definition_id'] = invalid_id
      assert_equal 1, import_task_csv(empty, rows.to_csv)[:errors].size
    end
    rows[0]['module_task_definition_id'] = source.id
    rows[0]['module_unit_id'] = destination.id
    assert_equal 1, import_task_csv(empty, rows.to_csv)[:errors].size
    assert_empty empty.task_definitions
  end

  def test_legacy_task_csv_can_still_update_an_existing_module_placement
    source = create_module_task
    placement = place_module_task(create_empty_unit, source)
    placement.update!(submission_opens_on: Date.current)
    rows = CSV.parse(placement.unit.task_definitions_csv, headers: true)
    %w[module_unit_id module_task_definition_id submission_opens_week submission_opens_day allow_student_skill_selection].each do |column|
      rows.delete(column)
    end
    rows[0]['weighting'] = '6'
    result = import_task_csv(placement.unit, rows.to_csv)
    assert_empty result[:errors], result
    assert_equal source, placement.reload.module_task_definition
    assert_equal 6, placement.weighting
    assert_equal Date.current, placement.submission_opens_on
  end

  def test_student_skill_selection_is_set_per_module_placement
    definition = create_module_task(upload_requirements: [{ 'key' => 'file0', 'name' => 'Answer', 'type' => 'document' }])
    unit = create_empty_unit
    placement = place_module_task(unit, definition)
    other_placement = place_module_task(create_empty_unit, definition)
    url = "/api/units/#{unit.id}/task_definitions/#{placement.id}"
    add_auth_header_for(user: unit.main_convenor_user)

    put_json url, { task_def: { allow_student_skill_selection: true, name: 'Local task name' } }
    assert_equal 200, last_response.status, last_response.body
    assert last_response_body.fetch('allow_student_skill_selection')
    assert placement.reload.student_skill_selection_enabled?
    assert_equal definition.name, placement.name
    assert_not definition.reload.allow_student_skill_selection?
    assert_not other_placement.reload.allow_student_skill_selection?

    definition.update!(name: 'Git fundamentals')
    assert placement.reload.student_skill_selection_enabled?

    put_json url, { task_def: { allow_student_skill_selection: false } }
    assert_equal 200, last_response.status, last_response.body
    assert_not last_response_body.fetch('allow_student_skill_selection')
    assert_not placement.reload.allow_student_skill_selection?
  end

  def test_removing_the_last_module_upload_disables_student_skill_selection_on_placements
    definition = create_module_task(upload_requirements: [{ 'key' => 'file0', 'name' => 'Answer', 'type' => 'document' }])
    placement = place_module_task(create_empty_unit, definition)
    placement.update!(allow_student_skill_selection: true)

    definition.update!(upload_requirements: [])

    assert_empty placement.reload.upload_requirements
    assert_not placement.allow_student_skill_selection?
    assert_not placement.update(allow_student_skill_selection: true)
    assert placement.errors[:upload_requirements].present?
  end

  def test_refusing_to_delete_an_imported_definition_keeps_its_files
    definition = create_module_task
    placement = place_module_task(create_empty_unit, definition)
    sheet = definition.task_sheet
    File.binwrite(sheet, 'shared sheet')

    assert_not definition.destroy
    assert_equal 'shared sheet', File.binread(sheet)

    placement.destroy!
    definition.reload.destroy!
    assert_not File.exist?(sheet)
  ensure
    FileUtils.rm_f(sheet) if sheet
  end

  def test_a_rejected_abbreviation_change_leaves_shared_files_at_the_original_path
    unit = create_empty_unit
    definition = create_module_task
    placement = place_module_task(unit, definition)
    settings = placement_settings.merge(name: 'Conflicting task', abbreviation: 'GIT2', tutorial_stream: unit.tutorial_streams.first)
    conflict = unit.task_definitions.create!(settings)
    sheet = definition.task_sheet
    File.binwrite(sheet, 'shared sheet')

    assert_raises(ActiveRecord::RecordInvalid) { definition.update!(abbreviation: conflict.abbreviation) }
    assert_equal 'GIT1', definition.reload.abbreviation
    assert_equal 'shared sheet', File.binread(placement.reload.task_sheet)

    definition.update!(abbreviation: 'GIT3')
    renamed_sheet = placement.reload.task_sheet
    assert_not File.exist?(sheet)
    assert_equal 'shared sheet', File.binread(renamed_sheet)
  ensure
    FileUtils.rm_f([sheet, renamed_sheet].compact)
  end

  def test_updating_a_module_ignores_teaching_dates
    add_auth_header_for(user: FactoryBot.create(:user, :convenor))
    post_json '/api/units', { unit: { name: 'Git basics', code: 'GIT', learning_module: true } }
    assert_equal 201, last_response.status, last_response.body
    assert_nil last_response_body['last_teaching_date']
    module_unit = Unit.find(last_response_body['id'])

    put_json "/api/units/#{module_unit.id}", {
      unit: { name: 'Git fundamentals', start_date: '2026-07-01', end_date: '2026-10-01', last_teaching_date: '1970-01-01' }
    }
    assert_equal 200, last_response.status, last_response.body
    assert_equal 'Git fundamentals', module_unit.reload.name
    assert_nil module_unit.start_date
    assert_nil module_unit.end_date
    assert_nil module_unit.last_teaching_date
  end

  def test_bulk_import_saves_selected_tasks_and_prerequisites_with_one_backfill_per_task
    project = create_teaching_project
    unit = project.unit
    student = project.student
    prerequisite = create_module_task
    selected = %w[GIT2 GIT3].map do |abbreviation|
      definition = prerequisite.unit.task_definitions.create!(name: abbreviation, abbreviation: abbreviation, upload_requirements: [])
      TaskPrerequisite.create!(task_definition: definition, prerequisite: prerequisite, task_status_id: TaskStatus.complete.id)
      definition
    end
    shared = selected.map do |definition|
      Task.for_module_student!(definition, student).tap { |task| task.update!(task_status: TaskStatus.complete, completion_date: Date.current) }
    end

    add_auth_header_for(user: unit.main_convenor_user)
    post_json "/api/units/#{unit.id}/module_task_definitions", { task_definition_ids: selected.map(&:id) }
    assert_equal 201, last_response.status, last_response.body
    source_ids = [prerequisite.id, *selected.map(&:id)]
    assert_equal source_ids.sort, last_response_body.pluck('module_task_definition_id').sort

    placements = unit.task_definitions
    assert_equal 3, placements.count
    placements.each do |placement|
      assert_equal unit.grade_values.first, placement.target_grade
      assert_equal 4, placement.weighting
      assert_equal unit.end_date.to_date, placement.due_date.to_date
    end
    assert_not project.tasks.exists?
    jobs = BackfillModuleTasksJob.jobs.pluck('args')
    assert_equal placements.map { |placement| [unit.id, [placement.id], placement.module_task_definition_id] }.sort, jobs.sort

    calculations = 0
    calculate_stats = Project.method(:create_task_stats_from)
    count_calculations = lambda do |*args|
      calculations += 1
      calculate_stats.call(*args)
    end
    Project.stub(:create_task_stats_from, count_calculations) do
      RefreshUnitProjectTaskStatsJob.drain
      BackfillModuleTasksJob.drain
      assert_equal [[project.id]], RefreshProjectTaskStatsJob.jobs.pluck('args')
      RefreshProjectTaskStatsJob.drain
    end

    assert_equal 1, calculations
    assert_equal shared.map(&:id).sort, project.tasks.pluck(:module_task_id).sort
    assert_equal [TaskStatus.complete.id], project.tasks.distinct.pluck(:task_status_id)
    assert_equal shared.map(&:id).sort, shared.first.project.tasks.ids.sort
  end

  def test_retrying_an_import_recovers_an_existing_placement_after_enqueue_fails
    project = create_teaching_project
    unit = project.unit
    student = project.student
    definition = create_module_task
    shared = Task.for_module_student!(definition, student)
    shared.update!(task_status: TaskStatus.complete, completion_date: Date.current)

    failed_enqueue = ->(*) { raise RedisClient::ConnectionError, 'Backfill could not be queued' }
    BackfillModuleTasksJob.stub(:perform_async, failed_enqueue) do
      assert_raises(RedisClient::ConnectionError) do
        ModuleTaskPlacement.add!(unit: unit, definition: definition, settings: placement_settings.merge(weighting: 7))
      end
    end

    placement = unit.task_definitions.sole
    assert_not project.tasks.exists?
    assert_empty BackfillModuleTasksJob.jobs

    add_auth_header_for(user: unit.main_convenor_user)
    url = "/api/units/#{unit.id}/module_task_definitions"
    payload = { task_definition_ids: [definition.id] }
    2.times do
      post_json url, payload
      assert_equal 201, last_response.status, last_response.body
      assert_equal [placement.id], last_response_body.pluck('id')
      assert_equal [[unit.id, [placement.id], definition.id]], BackfillModuleTasksJob.jobs.pluck('args')
    end
    assert_equal 7, placement.reload.weighting

    BackfillModuleTasksJob.drain
    assert_equal shared.id, project.tasks.sole.module_task_id
    assert_equal TaskStatus.complete, project.tasks.sole.task_status

    RefreshUnitProjectTaskStatsJob.drain
    post_json url, payload
    assert_equal 201, last_response.status, last_response.body
    assert_empty BackfillModuleTasksJob.jobs
    assert_empty RefreshUnitProjectTaskStatsJob.jobs
  end

  def test_hourly_reconciliation_queues_only_missing_links_in_active_units
    active_unit, archived_unit = Array.new(2) { create_empty_unit }
    archived_unit.update!(active: false)
    student = FactoryBot.create(:user, :student)
    no_shared_work = FactoryBot.create(:user, :student)
    active_project = active_unit.enrol_student(student, active_unit.tutorials.first.campus)
    other_project = active_unit.enrol_student(no_shared_work, active_unit.tutorials.first.campus)
    archived_project = archived_unit.enrol_student(student, archived_unit.tutorials.first.campus)
    withdrawn_student = FactoryBot.create(:user, :student)
    withdrawn_project = active_unit.enrol_student(withdrawn_student, active_unit.tutorials.first.campus)
    withdrawn_project.update!(enrolled: false)
    definition = create_module_task
    shared = Task.for_module_student!(definition, student)
    Task.for_module_student!(definition, withdrawn_student)

    placement = BackfillModuleTasksJob.stub(:perform_async, nil) do
      place_module_task(archived_unit, definition)
      place_module_task(active_unit, definition)
    end
    reconciler = ReconcileModuleTaskLinksJob.new
    reconciler.perform
    assert_equal [[active_unit.id, [placement.id], definition.id]], BackfillModuleTasksJob.jobs.pluck('args')

    BackfillModuleTasksJob.drain
    assert_equal shared.id, active_project.tasks.sole.module_task_id
    assert_not other_project.tasks.exists?
    assert_not archived_project.tasks.exists?
    assert_not withdrawn_project.tasks.exists?
    assert_not definition.unit.projects.exists?(user: no_shared_work)

    reconciler.perform
    assert_empty BackfillModuleTasksJob.jobs
  end

  def test_module_source_editing_requires_the_convenor_unit_role
    definition = create_module_task
    unit = definition.unit
    unit.employ_staff(FactoryBot.create(:user, :convenor), Role.convenor)
    staff = FactoryBot.create(:user, :convenor)
    url = "/api/units/#{unit.id}/task_definitions/#{definition.id}"
    add_auth_header_for(user: staff)

    put_json url, { task_def: { name: 'Git branches' } }
    assert_equal 403, last_response.status, last_response.body

    staff_role = unit.employ_staff(staff, Role.tutor)
    put_json url, { task_def: { name: 'Git branches' } }
    assert_equal 403, last_response.status, last_response.body

    staff_role.update!(role: Role.convenor)
    put_json url, { task_def: { name: 'Git branches' } }
    assert_equal 200, last_response.status, last_response.body
    assert_equal 'Git branches', definition.reload.name

    get '/api/unit_roles'
    assert_equal 200, last_response.status, last_response.body
    assert_includes last_response_body.pluck('id'), staff_role.id
  end

  def test_students_see_current_module_requirements_and_their_shared_progress
    student = FactoryBot.create(:user, :student)
    unit_a = create_empty_unit
    unit_b = create_empty_unit
    project_a = unit_a.enrol_student(student, unit_a.tutorials.first.campus)
    project_b = unit_b.enrol_student(student, unit_b.tutorials.first.campus)
    project_a.update!(target_grade: 1)
    project_b.update!(target_grade: 1)

    required = create_module_task
    optional = required.unit.task_definitions.create!(name: 'Git merges', abbreviation: 'GIT2', upload_requirements: [])
    unplaced = required.unit.task_definitions.create!(name: 'Git branches', abbreviation: 'GIT3', upload_requirements: [])
    place_module_task(unit_a, required)
    place_module_task(unit_b, required)
    ModuleTaskPlacement.add!(unit: unit_b, definition: optional, settings: placement_settings.merge(target_grade: 2))
    Task.for_module_student!(required, student).update!(task_status: TaskStatus.complete, completion_date: Date.current)
    other_student = FactoryBot.create(:user, :student)
    Task.for_module_student!(unplaced, other_student).update!(task_status: TaskStatus.complete, completion_date: Date.current)

    add_auth_header_for(user: student)
    assert_no_difference 'Task.count' do
      get '/api/learning_modules/enrolled'
    end
    assert_equal 200, last_response.status, last_response.body
    assert_equal [required.unit_id], last_response_body.pluck('id')
    tasks = last_response_body.first.fetch('tasks').index_by { |task| task.fetch('id') }
    assert_equal 'complete', tasks.fetch(required.id).fetch('status')
    assert_equal [project_a.id, project_b.id].sort, tasks.fetch(required.id).fetch('placements').pluck('project_id').sort
    assert(tasks.fetch(required.id).fetch('placements').all? { |placement| placement.fetch('required') })
    assert_equal [false], tasks.fetch(optional.id).fetch('placements').pluck('required')
    assert_empty tasks.fetch(unplaced.id).fetch('placements')
    assert_equal 'not_started', tasks.fetch(unplaced.id).fetch('status')

    module_project = required.unit.projects.find_by!(user: student)
    assert_no_difference ['Project.count', 'Task.count'] do
      post "/api/learning_modules/enrolled/#{required.unit_id}/project"
      assert_equal 201, last_response.status, last_response.body
      assert_equal module_project.id, last_response_body.fetch('project_id')
    end
    get "/api/projects/#{module_project.id}"
    assert_equal 200, last_response.status, last_response.body
    assert_equal [unit_a.code, unit_b.code].sort, last_response_body.fetch('required_module_tasks').fetch(required.id.to_s).sort

    add_auth_header_for(user: other_student)
    get "/api/projects/#{module_project.id}"
    assert_equal 403, last_response.status, last_response.body
    post "/api/learning_modules/enrolled/#{required.unit_id}/project"
    assert_equal 404, last_response.status, last_response.body

    add_auth_header_for(user: student)
    project_a.update!(enrolled: false)
    unit_b.update!(active: false)
    get '/api/learning_modules/enrolled'
    assert_equal 200, last_response.status, last_response.body
    assert_empty last_response_body
    get "/api/projects/#{module_project.id}"
    assert_equal 403, last_response.status, last_response.body
  end

  def test_module_dashboard_links_to_teaching_tasks
    student = FactoryBot.create(:user, :student)
    source = create_module_task
    first, second = Array.new(2) do
      unit = create_empty_unit
      project = unit.enrol_student(student, unit.tutorials.first.campus)
      project.update!(target_grade: 1)
      project
    end
    first_target = Date.current + 3.days
    first_placement = ModuleTaskPlacement.add!(unit: first.unit, definition: source, settings: placement_settings(target_date: first_target).merge(submission_opens_on: Date.tomorrow))
    ModuleTaskPlacement.add!(unit: second.unit, definition: source, settings: placement_settings.merge(target_grade: 2))
    module_project = Project.for_module_student!(source.unit, student)

    add_auth_header_for(user: student)
    get "/api/projects/#{module_project.id}"
    assert_equal 200, last_response.status, last_response.body

    links = last_response_body.fetch('module_task_placements').fetch(source.id.to_s).index_by { |placement| placement.fetch('project_id') }
    assert_equal [first.id, second.id].sort, links.keys.sort
    assert_equal({
                   'unit_code' => first.unit.code,
                   'project_id' => first.id,
                   'task_abbreviation' => first_placement.abbreviation,
                   'required' => true,
                   'submission_opens_on' => Date.tomorrow.iso8601,
                   'start_date' => first_placement.start_date.to_date.iso8601,
                   'target_date' => first_target.iso8601
                 }, links.fetch(first.id))
    assert_equal false, links.fetch(second.id).fetch('required')
  end

  def test_module_project_uses_module_tasks_and_keeps_personal_dates
    teaching_unit = create_empty_unit
    student = FactoryBot.create(:user, :student)
    teaching_project = teaching_unit.enrol_student(student, teaching_unit.tutorials.first.campus)
    teaching_project.update!(target_grade: 1)
    source = create_module_task
    definition = place_module_task(teaching_unit, source)

    add_auth_header_for(user: student)
    post "/api/learning_modules/enrolled/#{source.unit_id}/project"
    assert_equal 201, last_response.status, last_response.body
    module_project = Project.find(last_response_body.fetch('project_id'))
    assert_not module_project.enrolled?
    assert_empty module_project.tasks
    url = "/api/projects/#{module_project.id}/task_def_id/#{source.id}"

    put_json "#{url}/target_dates", { target_start_date: Date.current, target_due_date: 5.days.from_now.to_date }
    assert_equal 200, last_response.status, last_response.body
    task = module_project.tasks.find_by!(task_definition: source)
    teaching_task = teaching_project.tasks.find_by!(task_definition: definition)
    assert_equal task.id, teaching_task.module_task_id
    assert_equal 5.days.from_now.to_date, task.target_due_date
    assert_nil teaching_task.target_due_date

    put_json "#{url}/plan", { extensions: 1 }
    assert_equal 403, last_response.status, last_response.body

    post_json "#{url}/comments", { comment: 'My module comment' }
    assert_equal 201, last_response.status, last_response.body
    comment = teaching_task.all_comments.find(last_response_body.fetch('id'))
    assert_equal task, comment.task
    assert_equal teaching_task, comment.teaching_task
    assert_equal teaching_task.tutor, comment.recipient
    assert teaching_unit.tasks_for_task_inbox(teaching_task.tutor).where(tasks: { id: teaching_task.id }).exists?

    ['ready_for_feedback', 'rff', 'assess in portfolio'].each do |trigger|
      put_json url, { trigger: trigger }
      assert_equal 403, last_response.status, last_response.body
    end
    assert_equal TaskStatus.not_started, task.reload.task_status

    put_json "/api/projects/#{teaching_project.id}/task_def_id/#{definition.id}", { trigger: 'ready_for_feedback' }
    assert_equal 200, last_response.status, last_response.body
    assert_equal TaskStatus.ready_for_feedback, task.reload.task_status
    assert_equal ModuleTaskSync.status_for(teaching_task.reload, TaskStatus.ready_for_feedback), teaching_task.task_status

    put_json "/api/projects/#{module_project.id}/reset_target_dates", {}
    assert_equal 200, last_response.status, last_response.body
    task.reload
    assert_nil task.target_start_date
    assert_nil task.target_due_date
  end

  def test_project_discussion_prompts_use_module_content_and_teaching_task_definition_ids
    project = create_teaching_project
    source = create_module_task
    placement = place_module_task(project.unit, source)
    local = FactoryBot.create(:task_definition, unit: project.unit, abbreviation: 'A1', outcome_count: 0)
    project.task_for_task_definition(placement).update!(task_status: TaskStatus.discuss, submission_date: 1.day.ago)
    project.task_for_task_definition(local).update!(task_status: TaskStatus.discuss)

    low = source.discussion_prompts.create!(content: 'What is a branch?', priority: 1)
    high = source.discussion_prompts.create!(content: 'How did you resolve the conflict?', priority: 3)
    local_prompt = local.discussion_prompts.create!(content: 'Explain your design.', priority: 2)

    add_auth_header_for(user: project.unit.main_convenor_user)
    get "/api/projects/#{project.id}/discussion_prompts"
    assert_equal 200, last_response.status, last_response.body
    assert_equal [local_prompt.id, high.id, low.id], last_response_body.pluck('id')
    assert_equal [local.id, placement.id, placement.id], last_response_body.pluck('task_definition_id')
    assert_equal high.content, last_response_body.second.fetch('content')

    # A later enrolment requires resubmission even while the module task is in Discuss.
    other_unit = create_empty_unit
    place_module_task(other_unit, source)
    other_project = other_unit.enrol_student(project.student, nil)
    add_auth_header_for(user: other_unit.main_convenor_user)
    get "/api/projects/#{other_project.id}/discussion_prompts"
    assert_equal 200, last_response.status, last_response.body
    assert_empty last_response_body
  end

  def test_module_comments_follow_the_original_unit_or_latest_teaching_submission
    student = FactoryBot.create(:user, :student)
    source = create_module_task
    first, second = Array.new(2) do
      project = create_teaching_project(student, target_grade: 1)
      project.task_for_task_definition(place_module_task(project.unit, source))
    end
    shared = first.module_task
    shared.task_submissions.create!(submission_time: Time.current, source_unit: second.unit)
    earlier_comment = first.add_text_comment(first.tutor, 'Check your output')
    add_auth_header_for(user: student)
    base_url = "/api/projects/#{shared.project_id}/task_def_id"

    post_json "#{base_url}/#{source.id}/comments", { comment: 'Can you review my submission?' }
    assert_equal 201, last_response.status, last_response.body
    assert_equal second, shared.comments.find(last_response_body.fetch('id')).teaching_task

    post_json "#{base_url}/#{source.id}/comments", { comment: 'Thanks for the feedback', reply_to_id: earlier_comment.id }
    assert_equal 201, last_response.status, last_response.body
    assert_equal first, shared.comments.find(last_response_body.fetch('id')).teaching_task

    optional = source.unit.task_definitions.create!(name: 'Extra practice', abbreviation: 'GIT2', upload_requirements: [])
    post_json "#{base_url}/#{optional.id}/comments", { comment: 'Can anyone review this?' }
    assert_equal 422, last_response.status, last_response.body
    assert_match(/No active teaching unit/, last_response_body.fetch('error'))
    assert_not TaskComment.exists?(task_id: optional.tasks.select(:id))
  end

  def test_module_dashboard_rejects_uploads_and_teaching_unit_accepts_them
    project = create_teaching_project
    unit = project.unit
    student = project.student
    project.update!(target_grade: 1)
    source = create_module_task(upload_requirements: [{ 'key' => 'file0', 'name' => 'Answer', 'type' => 'document' }])
    placement = place_module_task(unit, source)
    shared = Task.for_module_student!(source, student)
    task = project.tasks.find_by!(task_definition: placement)
    note = 'Please check my answer'
    add_auth_header_for(user: student)

    post "/api/projects/#{shared.project_id}/task_def_id/#{source.id}/submission",
         { file0: submission_pdf, comment: note }
    assert_equal 403, last_response.status, last_response.body
    assert_not shared.comments.exists?(comment: note)

    post "/api/projects/#{project.id}/task_def_id/#{placement.id}/submission",
         { file0: submission_pdf, comment: note }
    assert_equal 201, last_response.status, last_response.body
    comment = shared.comments.find_by!(comment: note)
    assert_equal task, comment.teaching_task
    assert_equal task.tutor, comment.recipient
  ensure
    FileUtils.rm_rf(task.student_work_dir(:new, false)) if task
  end

  def test_explicit_portfolio_uploads_are_rejected_before_creating_module_work
    project = create_teaching_project(target_grade: 1)
    source = create_module_task(upload_requirements: [{ 'key' => 'file0', 'name' => 'Answer', 'type' => 'document' }])
    placement = place_module_task(project.unit, source)
    url = "/api/projects/#{project.id}/task_def_id/#{placement.id}/submission"

    [[project.student, 'assess_in_portfolio'], [project.unit.main_convenor_user, '"assess_in_portfolio"']].each do |user, trigger|
      add_auth_header_for(user: user)
      assert_no_difference ['Task.count', 'TaskComment.count', 'TaskSubmission.count', 'AcceptSubmissionJob.jobs.size'] do
        post url, { file0: submission_pdf, trigger: trigger, comment: 'Check my work' }
        assert_equal 403, last_response.status, last_response.body
        assert_match(/Learning module tasks/, last_response_body.fetch('error'))
      end
    end
  end

  def test_manual_portfolio_status_cannot_requeue_module_work_in_another_unit
    student = FactoryBot.create(:user, :student)
    source = create_module_task
    task, other = Array.new(2) do
      project = create_teaching_project(student, target_grade: 1)
      project.task_for_task_definition(place_module_task(project.unit, source))
    end
    tutor = task.unit.main_convenor_user
    assert task.trigger_transition(trigger: 'ready_for_feedback', by_user: student)
    assert task.trigger_transition(trigger: 'fix', by_user: tutor)
    url = "/api/projects/#{task.project_id}/task_def_id/#{task.task_definition_id}"

    [[student, 'aip'], [tutor, 'assess_in_portfolio'], [tutor, 'Assess in Portfolio']].each do |user, trigger|
      add_auth_header_for(user: user)
      assert_no_difference ['TaskComment.count', 'TaskSubmission.count'] do
        put_json url, { trigger: trigger }
        assert_equal 403, last_response.status, last_response.body
      end
    end
    [task, task.module_task, other].each do |record|
      assert_equal TaskStatus.fix_and_resubmit, record.reload.task_status
    end
  end

  def test_local_portfolio_only_tasks_still_accept_explicit_portfolio_uploads
    project = create_teaching_project
    definition = FactoryBot.create(:task_definition, unit: project.unit, outcome_count: 0, assess_in_portfolio_only: true,
                                                     upload_requirements: [{ 'key' => 'file0', 'name' => 'Answer', 'type' => 'document' }])
    task = project.task_for_task_definition(definition)
    add_auth_header_for(user: project.student)

    post "/api/projects/#{project.id}/task_def_id/#{definition.id}/submission", { file0: submission_pdf, trigger: 'assess_in_portfolio' }
    assert_equal 201, last_response.status, last_response.body
    assert_equal TaskStatus.assess_in_portfolio, task.reload.task_status
  ensure
    FileUtils.rm_rf(task.student_work_dir(:new, false)) if task
  end

  def test_a_module_with_only_above_target_tasks_is_hidden
    project = create_teaching_project
    unit = project.unit
    student = project.student
    project.update!(target_grade: 1)
    definition = create_module_task
    ModuleTaskPlacement.add!(unit: unit, definition: definition, settings: placement_settings.merge(target_grade: 2))

    add_auth_header_for(user: student)
    get '/api/learning_modules/enrolled'
    assert_equal 200, last_response.status, last_response.body
    assert_empty last_response_body

    project.update!(target_grade: 2)
    get '/api/learning_modules/enrolled'
    assert_equal 200, last_response.status, last_response.body
    assert_equal [definition.unit_id], last_response_body.pluck('id')
    assert_not definition.unit.projects.exists?(user: student)
  end

  def test_a_closed_module_placement_waits_for_a_new_submission
    closed_unit, open_unit = Array.new(2) { create_empty_unit }
    student = FactoryBot.create(:user, :student)
    project = closed_unit.enrol_student(student, closed_unit.tutorials.first.campus)
    project.update!(target_grade: 1)
    open_project = open_unit.enrol_student(student, open_unit.tutorials.first.campus)
    source = create_module_task
    opening_date = Date.current + 1.day
    placement = ModuleTaskPlacement.add!(unit: closed_unit, definition: source, settings: placement_settings.merge(submission_opens_on: opening_date))
    open_placement = place_module_task(open_unit, source)

    add_auth_header_for(user: student)
    open_url = "/api/projects/#{open_project.id}/task_def_id/#{open_placement.id}"
    put_json open_url, { trigger: 'ready_for_feedback' }
    assert_equal 200, last_response.status, last_response.body

    task = project.tasks.find_by!(task_definition: placement)
    open_task = open_project.tasks.find_by!(task_definition: open_placement)
    shared = task.module_task
    assert_equal TaskStatus.ready_for_feedback, shared.task_status
    assert_equal TaskStatus.not_started, task.task_status
    assert_equal TaskStatus.ready_for_feedback, open_task.task_status
    assert_not closed_unit.tasks_for_task_inbox(closed_unit.main_convenor_user).where(tasks: { id: task.id }).exists?

    closed_url = "/api/projects/#{project.id}/task_def_id/#{placement.id}"
    add_auth_header_for(user: closed_unit.main_convenor_user)
    post_json "#{closed_url}/comments", { comment: 'Please update your solution.' }
    assert_equal 201, last_response.status, last_response.body
    put_json closed_url, { trigger: 'fix' }
    assert_equal 200, last_response.status, last_response.body
    assert_equal TaskStatus.fix_and_resubmit, shared.reload.task_status
    assert_equal TaskStatus.fix_and_resubmit, task.reload.task_status
    assert_equal TaskStatus.fix_and_resubmit, open_task.reload.task_status

    add_auth_header_for(user: student)
    put_json closed_url, { trigger: 'ready_for_feedback' }
    assert_equal 403, last_response.status, last_response.body
    assert_match(/Submissions open on/, last_response_body.fetch('error'))

    put_json open_url, { trigger: 'ready_for_feedback' }
    assert_equal 200, last_response.status, last_response.body
    assert_equal TaskStatus.ready_for_feedback, shared.reload.task_status
    assert_equal TaskStatus.ready_for_feedback, open_task.reload.task_status
    assert_equal TaskStatus.fix_and_resubmit, task.reload.task_status
    assert_not closed_unit.tasks_for_task_inbox(closed_unit.main_convenor_user).where(tasks: { id: task.id }).exists?

    travel_to(opening_date.in_time_zone + 1.hour) do
      assert_equal TaskStatus.fix_and_resubmit, task.reload.task_status
      add_auth_header_for(user: student)
      put_json open_url, { trigger: 'ready_for_feedback' }

      assert_equal 200, last_response.status, last_response.body
      assert_equal TaskStatus.ready_for_feedback, task.reload.task_status
      assert closed_unit.tasks_for_task_inbox(closed_unit.main_convenor_user).where(tasks: { id: task.id }).exists?
      assert_equal Time.current, task.submission_date
      assert_equal 3, shared.task_submissions.count
    end
  end

  def test_a_tutor_can_upload_before_a_module_placement_opens
    unit = create_empty_unit
    tutor = FactoryBot.create(:user, :tutor)
    unit.employ_staff(tutor, Role.tutor)
    student = FactoryBot.create(:user, :student)
    project = unit.enrol_student(student, unit.tutorials.first.campus)
    definition = create_module_task(upload_requirements: [{ 'key' => 'file0', 'name' => 'Answer', 'type' => 'document' }])
    placement = ModuleTaskPlacement.add!(unit: unit, definition: definition, settings: placement_settings.merge(submission_opens_on: Date.tomorrow))
    task = project.task_for_task_definition(placement)
    url = "/api/projects/#{project.id}/task_def_id/#{placement.id}/submission"

    add_auth_header_for(user: student)
    post url, { file0: submission_pdf }
    assert_equal 403, last_response.status, last_response.body
    assert_match(/Submissions open on/, last_response_body.fetch('error'))

    add_auth_header_for(user: tutor)
    post url, { file0: submission_pdf, accepted_tii_eula: false }
    assert_equal 201, last_response.status, last_response.body
    assert_equal TaskStatus.ready_for_feedback, task.reload.task_status
    assert_equal TaskStatus.ready_for_feedback, task.module_task.task_status
    assert_includes AcceptSubmissionJob.jobs.pluck('args'), [task.id, tutor.id, false, false]
  ensure
    FileUtils.rm_rf(task.student_work_dir(:new, false)) if task
  end

  def test_replacing_module_files_after_the_deadline_keeps_accepted_placements_ready
    student = FactoryBot.create(:user, :student)
    source = create_module_task(upload_requirements: [{ 'key' => 'file0', 'name' => 'Answer', 'type' => 'document' }])
    settings = placement_settings(target_date: Date.tomorrow, due_date: Date.tomorrow)
    task, other_task = Array.new(2) do
      project = create_teaching_project(student)
      project.task_for_task_definition(place_module_task(project.unit, source, settings: settings))
    end
    assert task.trigger_transition(trigger: 'ready_for_feedback', by_user: student)
    accepted_at = task.reload.submission_date

    travel 4.days do
      add_auth_header_for(user: student)
      post "/api/projects/#{task.project_id}/task_def_id/#{task.task_definition_id}/submission", { file0: submission_pdf }

      assert_equal 201, last_response.status, last_response.body
      shared = task.module_task
      [task, other_task, shared].each do |placement_task|
        placement_task.reload
        assert_equal TaskStatus.ready_for_feedback, placement_task.task_status
        assert_equal accepted_at, placement_task.submission_date
        assert_equal Time.current, placement_task.file_uploaded_at
      end
      assert_equal Time.current, shared.task_submissions.order(:submission_time).last.submission_time
    end
  ensure
    FileUtils.rm_rf(task.student_work_dir(:new, false)) if task
  end

  def test_replacing_module_submission_clears_similarity_results_across_placements
    unit, other_unit = Array.new(2) { create_empty_unit }
    student = FactoryBot.create(:user, :student)
    project = unit.enrol_student(student, unit.tutorials.first.campus)
    other_project = other_unit.enrol_student(student, other_unit.tutorials.first.campus)
    definition = create_module_task(upload_requirements: [{ 'key' => 'file0', 'name' => 'Answer', 'type' => 'document' }])
    placement = place_module_task(unit, definition)
    other_placement = place_module_task(other_unit, definition)
    task = project.task_for_task_definition(placement)
    other_task = other_project.tasks.find_by!(task_definition: other_placement)
    shared = task.module_task
    peer_project = other_unit.enrol_student(FactoryBot.create(:user, :student), other_unit.tutorials.first.campus)
    peer_task = peer_project.task_for_task_definition(other_placement)

    old_results = [
      TaskSimilarity.create!(task: task, pct: 95, flagged: true),
      TaskSimilarity.create!(task: shared, pct: 95, flagged: true),
      JplagTaskSimilarity.create!(task: other_task, other_task: peer_task, pct: 95, flagged: true),
      JplagTaskSimilarity.create!(task: peer_task, other_task: other_task, pct: 95, flagged: true),
      MossTaskSimilarity.create!(task: peer_task, other_task: other_task, pct: 95, flagged: true)
    ]
    unrelated = TaskSimilarity.create!(task: peer_task, pct: 95, flagged: true)

    add_auth_header_for(user: student)
    url = "/api/projects/#{project.id}/task_def_id/#{placement.id}/submission"
    post url, { file0: submission_pdf }

    assert_equal 201, last_response.status, last_response.body
    assert_not TaskSimilarity.exists?(id: old_results.map(&:id))
    assert TaskSimilarity.exists?(unrelated.id)
    assert_equal task.reload.file_uploaded_at, other_task.reload.file_uploaded_at
    assert_equal task.file_uploaded_at, shared.reload.file_uploaded_at
    assert_nil peer_task.reload.file_uploaded_at
  ensure
    FileUtils.rm_rf(task.student_work_dir(:new, false)) if task
  end

  def test_importing_a_dependant_while_its_prerequisite_is_backfilling
    unit = create_empty_unit
    prerequisite = create_module_task
    dependent = create_dependent_module_task(prerequisite, TaskStatus.complete)
    add_auth_header_for(user: unit.main_convenor_user)

    post_json "/api/units/#{unit.id}/module_task_definitions", { task_definition_ids: [prerequisite.id] }
    assert_equal 201, last_response.status, last_response.body
    post_json "/api/units/#{unit.id}/module_task_definitions", { task_definition_ids: [dependent.id] }
    assert_equal 201, last_response.status, last_response.body
    assert_equal [prerequisite.id, dependent.id].sort, BackfillModuleTasksJob.jobs.pluck('args').pluck(2).sort
  end

  def test_module_prerequisite_uses_each_teaching_units_deadline_outcome
    late = create_teaching_project(target_grade: 1)
    on_time = create_teaching_project(late.student, target_grade: 1)
    prerequisite = create_module_task
    dependent = create_dependent_module_task(prerequisite, TaskStatus.ready_for_feedback)
    overdue = placement_settings(target_date: Date.current - 3.days, due_date: Date.current - 3.days)
    late_prerequisite = place_module_task(late.unit, prerequisite, settings: overdue)
    late_dependent = place_module_task(late.unit, dependent)
    on_time_dependent = place_module_task(on_time.unit, dependent)

    task = late.task_for_task_definition(late_prerequisite)
    assert task.trigger_transition(trigger: 'ready_for_feedback', by_user: late.student)
    assert_equal TaskStatus.time_exceeded, task.reload.task_status
    assert_equal TaskStatus.ready_for_feedback, task.module_task.task_status

    add_auth_header_for(user: late.student)
    put_json "/api/projects/#{late.id}/task_def_id/#{late_dependent.id}", { trigger: 'ready_for_feedback' }
    assert_equal 409, last_response.status, last_response.body
    assert_includes last_response_body.fetch('error'), late_prerequisite.abbreviation

    put_json "/api/projects/#{on_time.id}/task_def_id/#{on_time_dependent.id}", { trigger: 'ready_for_feedback' }
    assert_equal 200, last_response.status, last_response.body
  end

  def test_new_enrolment_cannot_use_a_shared_discuss_prerequisite_until_local_progress_qualifies
    original = create_teaching_project
    prerequisite = create_module_task
    dependent = create_dependent_module_task(prerequisite, TaskStatus.discuss)
    original_task = original.task_for_task_definition(place_module_task(original.unit, prerequisite))
    original_task.update!(task_status: TaskStatus.discuss, submission_date: 1.day.ago)

    destination = create_empty_unit
    placement = place_module_task(destination, dependent)
    project = destination.enrol_student(original.student, nil)
    requirement = placement.task_prerequisites.sole
    tasks_by_definition = project.tasks.index_by(&:task_definition_id)
    assert_equal TaskStatus.fix_and_resubmit, tasks_by_definition.fetch(requirement.prerequisite_id).task_status
    assert_not requirement.met_for?(project, tasks_by_definition: tasks_by_definition)

    add_auth_header_for(user: original.student)
    url = "/api/projects/#{project.id}/task_def_id/#{placement.id}"
    put_json url, { trigger: 'ready_for_feedback' }
    assert_equal 409, last_response.status, last_response.body

    original_task.update!(task_status: TaskStatus.complete, completion_date: Date.current)
    put_json url, { trigger: 'ready_for_feedback' }
    assert_equal 200, last_response.status, last_response.body
  end

  def test_adding_and_removing_a_module_task_refreshes_stats_without_creating_work
    unit = create_empty_unit
    project = unit.enrol_student(FactoryBot.create(:user, :student), nil)
    regular = unit.task_definitions.create!(
      name: 'Regular task', abbreviation: 'T1', target_grade: project.target_grade, weighting: 1,
      start_date: Date.current, target_date: Date.current + 1.week, tutorial_stream: unit.tutorial_streams.first
    )
    project.task_for_task_definition(regular).update!(task_status: TaskStatus.complete)
    definition = create_module_task
    placement = ModuleTaskPlacement.add!(unit: unit, definition: definition, settings: placement_settings.merge(target_grade: project.target_grade))

    RefreshUnitProjectTaskStatsJob.drain
    assert_equal 0.5, JSON.parse(project.reload.task_stats).fetch('green_pct')
    assert_not definition.unit.projects.exists?(user: project.user)

    BackfillModuleTasksJob.drain
    add_auth_header_for(user: unit.main_convenor_user)
    delete_json "/api/units/#{unit.id}/task_definitions/#{placement.id}"
    assert_equal 200, last_response.status, last_response.body
    RefreshUnitProjectTaskStatsJob.drain
    assert_equal 1.0, JSON.parse(project.reload.task_stats).fetch('green_pct')
  end

  def test_changing_a_placements_target_grade_refreshes_the_affected_projects
    project = create_teaching_project(target_grade: 0)
    placement = place_module_task(project.unit, create_module_task)
    project.task_for_task_definition(placement).update!(task_status: TaskStatus.complete)
    RefreshUnitProjectTaskStatsJob.drain
    assert_equal 0.0, JSON.parse(project.reload.task_stats).fetch('green_pct')

    placement.update!(target_grade: 0)
    RefreshUnitProjectTaskStatsJob.drain
    assert_equal 1.0, JSON.parse(project.reload.task_stats).fetch('green_pct')

    placement.update!(target_grade: 1)
    RefreshUnitProjectTaskStatsJob.drain
    assert_equal 0.0, JSON.parse(project.reload.task_stats).fetch('green_pct')
  end

  def test_opening_a_module_task_links_it_to_other_enrolled_units
    student = FactoryBot.create(:user, :student)
    project_a, project_b = Array.new(2) { create_teaching_project(student) }
    unit_a = project_a.unit
    unit_b = project_b.unit
    definition = create_module_task
    placement_a = place_module_task(unit_a, definition)
    placement_b = place_module_task(unit_b, definition)
    BackfillModuleTasksJob.drain
    assert_not definition.unit.projects.exists?(user: student)

    add_auth_header_for(user: student)
    url = "/api/projects/#{project_a.id}/task_def_id/#{placement_a.id}/module_task"
    post_json url, {}
    assert_equal 201, last_response.status, last_response.body
    task_a = project_a.tasks.find_by!(task_definition: placement_a)
    task_b = project_b.tasks.find_by!(task_definition: placement_b)
    assert_equal task_a.id, last_response_body['id']
    assert_equal task_a.module_task_id, last_response_body.fetch('module_task_id')
    assert_equal task_a.module_task_id, task_b.module_task_id

    post_json url, {}
    assert_equal task_a.id, last_response_body['id']
    assert_equal [task_a.module_task_id], task_a.module_task.project.tasks.ids

    get "/api/projects/#{project_b.id}"
    assert_equal 200, last_response.status, last_response.body
    assert_equal task_a.module_task_id, last_response_body.fetch('tasks').sole.fetch('module_task_id')
  end

  def test_placements_only_link_directly_to_the_students_module_task
    first, second = module_reporting_tasks
    shared = first.module_task

    first.module_task = first
    assert_not first.valid?
    assert first.errors.of_kind?(:module_task, 'must link directly to a learning module task')

    first.module_task = second
    assert_not first.valid?
    assert first.errors.of_kind?(:module_task, 'must link directly to a learning module task')

    shared.module_task = second
    assert_not shared.valid?
    assert shared.errors[:module_task].present?

    first.reload
    first.project = first.unit.enrol_student(FactoryBot.create(:user, :student), first.project.campus)
    assert_not first.valid?
    assert first.errors[:module_task].present?
  end

  def test_link_rejects_a_matching_definition_stored_in_a_teaching_unit
    project = create_teaching_project
    definition = create_module_task
    placement = place_module_task(project.unit, definition)
    misplaced = project.tasks.create!(task_definition: definition, task_status: TaskStatus.not_started)
    task = project.tasks.build(task_definition: placement, module_task: misplaced, task_status: TaskStatus.not_started)

    assert_not task.valid?
    assert task.errors[:module_task].present?
  end

  def test_mirroring_updates_discussion_tracking_stats_and_broadcasts_once_after_commit
    first, second = module_reporting_tasks
    shared = first.module_task
    broadcasts = []
    record_status = ->(task, event) { broadcasts << task.id if event == 'status_changed' }
    sync = ModuleTaskSync.method(:from_task!)
    sync_once = lambda do |task, **options|
      assert_equal first.id, task.id
      sync.call(task, **options)
    end

    TaskChannel.stub(:broadcast_event, record_status) do
      ModuleTaskSync.stub(:from_task!, sync_once) do
        Task.transaction(requires_new: true) do
          first.update!(task_status: TaskStatus.discuss)
          assert_empty broadcasts
        end
      end
      assert_equal [first.id, second.id, shared.id].sort, broadcasts.sort
      assert second.reload.moved_to_discuss_at
      assert shared.reload.moved_to_discuss_at
      assert_equal 1.0, JSON.parse(second.project.reload.task_stats).fetch('green_pct')

      broadcasts.clear
      first.update!(times_assessed: 1)
      assert_equal 1, second.reload.times_assessed
      assert_empty broadcasts
    end

    first.update!(task_status: TaskStatus.working_on_it)
    assert_nil second.reload.moved_to_discuss_at
    assert_nil shared.reload.moved_to_discuss_at
  end

  def test_submission_feedback_and_comments_are_shared_but_deadlines_are_local
    student = FactoryBot.create(:user, :student)
    project_a, project_b = Array.new(2) { create_teaching_project(student) }
    unit_a = project_a.unit
    unit_b = project_b.unit
    definition = create_module_task

    overdue = placement_settings(target_date: Date.current - 3.days, due_date: Date.current - 3.days)
    placement_a = ModuleTaskPlacement.add!(unit: unit_a, definition: definition, settings: overdue)
    placement_b = place_module_task(unit_b, definition)

    task_a = project_a.task_for_task_definition(placement_a)
    task_b = project_b.tasks.find_by!(task_definition: placement_b)
    assert_equal task_a.module_task_id, task_b.module_task_id

    add_auth_header_for(user: student)
    put_json "/api/projects/#{project_a.id}/task_def_id/#{placement_a.id}", { trigger: 'ready_for_feedback' }
    assert_equal 200, last_response.status, last_response.body
    assert_equal TaskStatus.time_exceeded, task_a.reload.task_status
    assert_equal TaskStatus.ready_for_feedback, task_b.reload.task_status
    assert_not unit_a.tasks_for_task_inbox(unit_a.main_convenor_user).where(tasks: { id: task_a.id }).exists?
    assert unit_b.tasks_for_task_inbox(unit_b.main_convenor_user).where(tasks: { id: task_b.id }).exists?
    assert_equal 'ready_for_feedback', task_a.module_task.reload.status.to_s
    assert_equal 1, task_a.module_task.task_submissions.count
    assert_equal unit_a.id, task_a.module_task.task_submissions.last.source_unit_id
    accepted_at = task_b.submission_date

    travel 1.minute do
      put_json "/api/projects/#{project_b.id}/task_def_id/#{placement_b.id}", { trigger: 'ready_for_feedback' }
      assert_equal 200, last_response.status, last_response.body
      submissions = task_a.module_task.task_submissions.order(:submission_time)
      assert_equal [unit_a.id, unit_b.id], submissions.pluck(:source_unit_id)
      assert_equal submissions.last.submission_time, task_a.reload.submission_date
      assert_equal accepted_at, task_b.reload.submission_date
    end

    post_json "/api/projects/#{project_a.id}/task_def_id/#{placement_a.id}/comments",
              { comment: 'Can a tutor review this?' }
    assert_equal 201, last_response.status, last_response.body
    source_comment_id = last_response_body['id']

    add_auth_header_for(user: unit_b.main_convenor_user)
    post_json "/api/projects/#{project_b.id}/task_def_id/#{placement_b.id}/comments",
              { comment: 'Feedback from the second unit.', reply_to_id: source_comment_id }
    assert_equal 201, last_response.status, last_response.body
    assert_equal source_comment_id, last_response_body['reply_to_id']
    assert task_a.all_comments.exists?(comment: 'Feedback from the second unit.')

    put_json "/api/projects/#{project_b.id}/task_def_id/#{placement_b.id}", { trigger: 'complete' }
    assert_equal 200, last_response.status, last_response.body
    assert_equal TaskStatus.complete, task_a.reload.task_status
    assert_equal TaskStatus.complete, task_b.reload.task_status
    assert_equal 'complete', task_a.module_task.reload.status.to_s
    assert_equal 1, task_a.module_task.task_submissions.where.not(assessment_time: nil).count
  end

  def test_tutors_cannot_delete_other_staff_feedback_on_shared_module_tasks
    unit, other_unit = Array.new(2) { create_empty_unit }
    tutor = FactoryBot.create(:user, :convenor)
    unit.employ_staff(tutor, Role.tutor)
    other_tutor = FactoryBot.create(:user, :tutor)
    other_unit.employ_staff(other_tutor, Role.tutor)

    student = FactoryBot.create(:user, :student)
    project = unit.enrol_student(student, unit.tutorials.first.campus)
    other_project = other_unit.enrol_student(student, other_unit.tutorials.first.campus)
    definition = create_module_task
    placement = place_module_task(unit, definition)
    other_placement = place_module_task(other_unit, definition)
    task = project.task_for_task_definition(placement)
    other_task = other_project.tasks.find_by!(task_definition: other_placement)
    tutor_comment = task.add_text_comment(tutor, 'Feedback from this unit')
    other_feedback = other_task.add_text_comment(other_tutor, 'Feedback from the other unit')
    student_comment = task.add_text_comment(student, 'My question')
    url = "/api/projects/#{project.id}/task_def_id/#{placement.id}/comments"

    add_auth_header_for(user: tutor)
    delete_json "#{url}/#{other_feedback.id}"
    assert_equal 403, last_response.status, last_response.body
    assert TaskComment.exists?(other_feedback.id)

    [tutor_comment, student_comment].each do |comment|
      delete_json "#{url}/#{comment.id}"
      assert_equal 204, last_response.status, last_response.body
      assert_not TaskComment.exists?(comment.id)
    end

    add_auth_header_for(user: unit.main_convenor_user)
    delete_json "#{url}/#{other_feedback.id}"
    assert_equal 204, last_response.status, last_response.body
    assert_not TaskComment.exists?(other_feedback.id)
  end

  def test_shared_work_survives_removing_the_last_placement
    unit, second_unit = Array.new(2) { create_empty_unit }
    student = FactoryBot.create(:user, :student)
    project = unit.enrol_student(student, unit.tutorials.first.campus)
    second_project = second_unit.enrol_student(student, second_unit.tutorials.first.campus)
    definition = create_module_task
    placement = place_module_task(unit, definition)
    second_placement = place_module_task(second_unit, definition)
    BackfillModuleTasksJob.drain
    task = project.task_for_task_definition(placement)
    shared = task.module_task
    assert_equal definition, shared.task_definition
    assert_equal definition.unit, shared.project.unit
    assert_not shared.project.enrolled?
    assert_not Project.for_user(student, true).exists?(id: shared.project_id)
    assert_not AuthorisationHelpers.authorise?(student, shared, :get)

    comment = task.add_text_comment(student, 'My work from this unit')
    submission = shared.task_submissions.create!(submission_time: Time.current, source_unit: unit)
    shared.update!(task_status: TaskStatus.complete, completion_date: Date.current)

    add_auth_header_for(user: unit.main_convenor_user)
    delete_json "/api/units/#{unit.id}/task_definitions/#{placement.id}"
    assert_equal 200, last_response.status, last_response.body
    assert_not TaskDefinition.exists?(placement.id)
    assert_not Task.exists?(task.id)
    assert_equal TaskStatus.complete, second_project.tasks.find_by!(task_definition: second_placement).task_status
    BackfillModuleTasksJob.new.perform(unit.id, [placement.id])
    assert_not project.tasks.exists?(task_definition_id: placement.id)

    add_auth_header_for(user: student)
    get "/api/module_tasks/#{shared.id}"
    assert_equal 200, last_response.status, last_response.body
    second_project.update!(enrolled: false)
    get "/api/module_tasks/#{shared.id}"
    assert_equal 403, last_response.status, last_response.body

    add_auth_header_for(user: second_unit.main_convenor_user)
    delete_json "/api/units/#{second_unit.id}/task_definitions/#{second_placement.id}"
    assert_equal 200, last_response.status, last_response.body
    assert_not TaskDefinition.exists?(second_placement.id)
    second_project.update!(enrolled: true)
    add_auth_header_for(user: student)
    get "/api/module_tasks/#{shared.id}"
    assert_equal 403, last_response.status, last_response.body

    assert_not shared.reload.project.reload.enrolled?
    assert_equal shared.id, comment.reload.task_id
    assert_equal shared.id, submission.reload.task_id

    placement = place_module_task(unit, definition)
    get "/api/module_tasks/#{shared.id}"
    assert_equal 200, last_response.status, last_response.body
    BackfillModuleTasksJob.drain
    replacement = project.tasks.find_by!(task_definition: placement)
    assert_not_equal task.id, replacement.id
    assert_equal shared.id, replacement.module_task_id
    assert_equal TaskStatus.complete, replacement.task_status
    assert replacement.all_comments.exists?(id: comment.id)
  end

  def test_backfill_blocks_inline_removal_until_it_finishes
    unit = create_empty_unit
    definition = create_module_task
    placement = place_module_task(unit, definition)
    unrelated_definition = definition.unit.task_definitions.create!(name: 'Git branches', abbreviation: 'GIT2', upload_requirements: [])
    unrelated = place_module_task(unit, unrelated_definition)
    add_auth_header_for(user: unit.main_convenor_user)
    url = "/api/units/#{unit.id}/task_definitions/#{placement.id}"
    unrelated_url = "/api/units/#{unit.id}/task_definitions/#{unrelated.id}"
    backfill_job = BackfillModuleTasksJob.jobs.first

    delete_json url
    assert_equal 409, last_response.status, last_response.body
    assert_match 'already being updated', last_response_body['error']
    assert TaskDefinition.exists?(placement.id)

    fail_backfill = lambda do |_worker, _args|
      delete_json url
      assert_equal 409, last_response.status, last_response.body
      assert TaskDefinition.exists?(placement.id)
      raise ActiveRecord::RecordNotSaved, 'Backfill failed'
    end
    BackfillModuleTasksJob.stub(:execute_job, fail_backfill) do
      assert_raises(ActiveRecord::RecordNotSaved) { BackfillModuleTasksJob.perform_one }
    end

    delete_json url
    assert_equal 409, last_response.status, last_response.body
    BackfillModuleTasksJob.process_job(backfill_job)

    delete_json url
    assert_equal 200, last_response.status, last_response.body
    assert_not TaskDefinition.exists?(placement.id)

    post_json "/api/units/#{unit.id}/module_task_definitions", { task_definition_ids: [definition.id] }
    assert_equal 201, last_response.status, last_response.body
    replacement = unit.task_definitions.find_by!(module_task_definition_id: definition.id)
    assert_includes BackfillModuleTasksJob.jobs.pluck('args'), [unit.id, [replacement.id], definition.id]

    delete_json unrelated_url
    assert_equal 409, last_response.status, last_response.body
    BackfillModuleTasksJob.drain
    delete_json unrelated_url
    assert_equal 200, last_response.status, last_response.body
    assert_not TaskDefinition.exists?(unrelated.id)
  ensure
    SidekiqUniqueJobs::Locksmith.new(backfill_job).unlock if backfill_job&.key?('lock_digest')
  end

  def test_pending_submission_work_blocks_inline_removal
    unit = create_empty_unit
    definition = create_module_task
    project = unit.enrol_student(FactoryBot.create(:user, :student), nil)
    placement = place_module_task(unit, definition)
    BackfillModuleTasksJob.drain
    task = project.task_for_task_definition(placement)
    SubmissionHistory.mark_pending(task)
    add_auth_header_for(user: unit.main_convenor_user)

    url = "/api/units/#{unit.id}/task_definitions/#{placement.id}"
    delete_json url
    assert_equal 409, last_response.status, last_response.body
    assert Task.exists?(task.id)

    SubmissionHistory.clear_pending(task)
    history = FactoryBot.create(:submission_history, task: task.module_task)
    assessment = FactoryBot.create(:overseer_assessment, submission_history: history, status: :pre_queued)
    delete_json url
    assert_equal 409, last_response.status, last_response.body

    assessment.update!(status: :passed)
    delete_json url
    assert_equal 200, last_response.status, last_response.body
    assert Task.exists?(task.module_task_id)
  ensure
    SubmissionHistory.clear_pending(task) if task
  end

  def test_reimport_replaces_an_orphaned_local_task_and_keeps_the_shared_work
    unit = create_empty_unit
    student = FactoryBot.create(:user, :student)
    project = unit.enrol_student(student, nil)
    definition = create_module_task
    old_placement = place_module_task(unit, definition)
    BackfillModuleTasksJob.drain
    original_task = project.task_for_task_definition(old_placement)
    original_task.update!(task_status: TaskStatus.discuss)
    module_task_id = original_task.module_task_id
    comment = original_task.add_text_comment(student, 'Keep my module work')

    old_placement.delete # Simulate an old deletion that bypassed dependent: :destroy.
    placement = place_module_task(unit, definition)
    BackfillModuleTasksJob.drain

    new_task = project.tasks.find_by!(task_definition: placement)
    assert_not Task.exists?(original_task.id)
    assert_equal module_task_id, new_task.module_task_id
    assert_equal TaskStatus.fix_and_resubmit, new_task.task_status
    assert_equal TaskStatus.discuss, new_task.module_task.task_status
    assert new_task.all_comments.exists?(comment.id)
  end

  def test_enrolling_after_placement_inherits_completion
    unit = create_empty_unit
    student = FactoryBot.create(:user, :student)
    definition = create_module_task
    shared = Task.for_module_student!(definition, student)
    shared.update!(task_status: TaskStatus.complete, completion_date: 2.years.ago)
    placement = place_module_task(unit, definition)

    project = unit.enrol_student(student, unit.tutorials.first.campus)
    task = project.tasks.find_by!(task_definition: placement)
    assert_equal shared.id, task.module_task_id
    assert_equal TaskStatus.complete, task.task_status
    assert_equal shared.completion_date, task.completion_date

    new_student = FactoryBot.create(:user, :student)
    new_project = unit.enrol_student(new_student, project.campus)
    assert_not new_project.tasks.exists?(task_definition: placement)
    assert_not definition.unit.projects.exists?(user: new_student)
  end

  def test_backfill_with_feedback_exceeded_still_links_the_next_students_completed_work
    definition = create_module_task
    original = create_teaching_project
    original.unit.update!(mark_late_submissions_as_assess_in_portfolio: false)
    earlier_placement = place_module_task(original.unit, definition)
    earlier_task = original.task_for_task_definition(earlier_placement)
    earlier_task.update!(task_status: TaskStatus.feedback_exceeded)
    assert_equal TaskStatus.feedback_exceeded, earlier_task.module_task.reload.task_status

    destination = create_empty_unit
    destination.update!(mark_late_submissions_as_assess_in_portfolio: true)
    resubmitting_project = destination.enrol_student(original.student, nil)
    completed_project = destination.enrol_student(FactoryBot.create(:user, :student), nil)
    completed = Task.for_module_student!(definition, completed_project.student)
    completed.update!(task_status: TaskStatus.complete, completion_date: Date.current)
    placement = place_module_task(destination, definition)

    BackfillModuleTasksJob.new.perform(destination.id, [placement.id], definition.id)
    assert_equal TaskStatus.fix_and_resubmit, resubmitting_project.tasks.find_by!(task_definition: placement).task_status
    assert_equal TaskStatus.feedback_exceeded, earlier_task.reload.task_status
    assert_equal TaskStatus.feedback_exceeded, earlier_task.module_task.task_status
    assert_equal TaskStatus.complete, completed_project.tasks.find_by!(task_definition: placement).task_status
  end

  def test_importing_after_late_submissions_preserves_each_previous_units_outcome
    first = create_teaching_project
    second = create_teaching_project(first.student)
    first.unit.update!(mark_late_submissions_as_assess_in_portfolio: false)
    second.unit.update!(mark_late_submissions_as_assess_in_portfolio: true)
    definition = create_module_task
    due_date = Date.current - 2.days
    overdue = placement_settings(target_date: due_date, due_date: due_date)
    first_placement = place_module_task(first.unit, definition, settings: overdue)
    second_placement = place_module_task(second.unit, definition, settings: overdue)
    first_task = first.task_for_task_definition(first_placement)
    second_task = second.task_for_task_definition(second_placement)
    assert first_task.trigger_transition(trigger: 'ready_for_feedback', by_user: first.student)
    assert second_task.reload.trigger_transition(trigger: 'ready_for_feedback', by_user: second.student)

    destination = create_teaching_project(first.student)
    placement = place_module_task(destination.unit, definition)
    BackfillModuleTasksJob.drain
    imported = destination.tasks.find_by!(task_definition: placement)
    assert_equal TaskStatus.fix_and_resubmit, imported.task_status
    assert_equal TaskStatus.time_exceeded, first_task.reload.task_status
    assert_equal TaskStatus.assess_in_portfolio, second_task.reload.task_status
    assert_equal TaskStatus.ready_for_feedback, imported.module_task.task_status
    assert_equal 2, imported.submission_records.count

    assert imported.trigger_transition(trigger: 'ready_for_feedback', by_user: destination.student)
    assert_equal TaskStatus.ready_for_feedback, imported.reload.task_status
    assert_equal 3, imported.submission_records.count
  end

  def test_new_enrolment_requires_resubmission_for_discuss_and_inherits_a_later_completion
    original = create_teaching_project
    definition = create_module_task
    original_task = original.task_for_task_definition(place_module_task(original.unit, definition))
    original_task.update!(task_status: TaskStatus.discuss, submission_date: 1.day.ago)

    destination = create_empty_unit
    placement = place_module_task(destination, definition)
    project = destination.enrol_student(original.student, nil)
    imported = project.tasks.find_by!(task_definition: placement)
    assert_equal TaskStatus.fix_and_resubmit, imported.task_status
    assert_equal TaskStatus.discuss, original_task.reload.task_status
    assert_equal TaskStatus.discuss, imported.module_task.task_status

    original_task.update!(task_status: TaskStatus.complete, completion_date: Date.current)
    assert_equal TaskStatus.complete, imported.reload.task_status
    assert_equal TaskStatus.complete, imported.module_task.task_status
    assert_equal original_task.completion_date, imported.completion_date
  end

  def test_importing_preserves_a_pending_submission_in_the_original_tutors_inbox
    original = create_teaching_project(target_grade: 1)
    definition = create_module_task
    pending = original.task_for_task_definition(place_module_task(original.unit, definition))
    assert pending.trigger_transition(trigger: 'ready_for_feedback', by_user: original.student)
    submitted_at = pending.reload.submission_date

    destination = create_teaching_project(original.student, target_grade: 1)
    placement = place_module_task(destination.unit, definition)
    BackfillModuleTasksJob.drain

    imported = destination.tasks.find_by!(task_definition: placement)
    assert_equal TaskStatus.fix_and_resubmit, imported.task_status
    assert_not destination.unit.tasks_for_task_inbox(destination.unit.main_convenor_user).where(tasks: { id: imported.id }).exists?
    assert_equal TaskStatus.ready_for_feedback, pending.reload.task_status
    assert_equal submitted_at, pending.submission_date
    assert original.unit.tasks_for_task_inbox(original.unit.main_convenor_user).where(tasks: { id: pending.id }).exists?
  end

  def test_reopening_a_shared_submission_allows_another_assessment
    unit = create_empty_unit
    definition = create_module_task
    project = unit.enrol_student(FactoryBot.create(:user, :student), nil)
    placement = place_module_task(unit, definition)
    task = project.task_for_task_definition(placement)
    tutor = unit.main_convenor_user
    submitted_at = 1.hour.ago
    task.update!(task_status: TaskStatus.fix_and_resubmit, submission_date: submitted_at)
    graded_submission = task.submission_records.create!(submission_time: submitted_at, source_unit: unit, assessment_time: Time.current, assessor: tutor)
    pdf = task.final_pdf_path
    File.binwrite(pdf, '%PDF-1.4 reused submission')

    assert task.reuse_existing_submission_for_feedback(tutor)
    reopened = task.submission_records.order(:submission_time, :id).last
    assert_nil reopened.assessment_time
    assert_equal graded_submission.submission_time, reopened.submission_time
    assert task.trigger_transition(trigger: 'complete', by_user: tutor)
    assert_equal TaskStatus.complete, task.module_task.reload.task_status
    assert reopened.reload.assessment_time.present?
  ensure
    FileUtils.rm_f(pdf) if pdf
  end

  def test_only_assessing_staff_can_change_a_shared_scorm_attempt
    project = create_teaching_project
    definition = create_module_task(scorm_enabled: true)
    placement = place_module_task(project.unit, definition)
    attempt = TestAttempt.create!(task: project.task_for_task_definition(placement).module_task)
    staff = FactoryBot.create(:user, :convenor)
    project.unit.employ_staff(staff, Role.convenor).update!(observer_only: true)
    url = "/api/test_attempts/#{attempt.id}?project_id=#{project.id}"
    add_auth_header_for(user: staff)
    patch url, { success_status: true }
    assert_equal 403, last_response.status, last_response.body
    delete url
    assert_equal 403, last_response.status, last_response.body
    assert_not attempt.reload.success_status

    other = create_teaching_project(project.student)
    other.unit.employ_staff(staff, Role.convenor)
    other.task_for_task_definition(place_module_task(other.unit, definition))
    attempt.update!(score_scaled: 1)
    patch url, { success_status: true }
    assert_equal 403, last_response.status, last_response.body
    url = "/api/test_attempts/#{attempt.id}?project_id=#{other.id}"
    patch url, { success_status: true }
    assert_equal 200, last_response.status, last_response.body
    assert_predicate attempt.reload, :success_status?
    delete url
    assert_predicate last_response, :successful?, last_response.body
    assert_not TestAttempt.exists?(attempt.id)
  end

  def test_scorm_attempt_limit_is_shared_across_unit_placements
    unit_a, unit_b = Array.new(2) { create_empty_unit }
    student = FactoryBot.create(:user, :student)
    definition = create_module_task(name: 'Git quiz', abbreviation: 'GITQ', scorm_enabled: true, scorm_attempt_limit: 1)
    attempts_a, attempts_b = [unit_a, unit_b].map do |unit|
      placement = place_module_task(unit, definition)
      project = unit.enrol_student(student, unit.tutorials.first.campus)
      project.update!(target_grade: 1)
      "/api/projects/#{project.id}/task_def_id/#{placement.id}/test_attempts"
    end

    add_auth_header_for(user: FactoryBot.create(:user, :student))
    post_json attempts_a, {}
    assert_equal 403, last_response.status, last_response.body
    assert_not definition.unit.projects.exists?(user: student)

    add_auth_header_for(user: student)
    post_json attempts_a, {}
    assert_equal 201, last_response.status, last_response.body
    attempt = TestAttempt.find(last_response_body['id'])
    attempt.update!(terminated: true)

    module_attempts = "/api/projects/#{attempt.task.project_id}/task_def_id/#{definition.id}/test_attempts"
    get module_attempts
    assert_equal 200, last_response.status, last_response.body
    assert_equal [attempt.id], last_response_body.pluck('id')
    post_json module_attempts, {}
    assert_equal 403, last_response.status, last_response.body

    get attempts_b
    assert_equal 200, last_response.status, last_response.body
    assert_equal [attempt.id], last_response_body.pluck('id')
    post_json attempts_b, {}
    assert_equal 400, last_response.status, last_response.body
    assert_includes last_response.body, 'Attempt limit has been reached'
  end

  def test_staff_task_list_reads_shared_requests_from_their_own_placement
    student = FactoryBot.create(:user, :student)
    definition = create_module_task
    first, second = Array.new(2) do
      unit = create_empty_unit
      placement = place_module_task(unit, definition)
      unit.enrol_student(student, nil).task_for_task_definition(placement)
    end

    request = first.apply_for_submission_access(student, 'Please allow me to submit early.')
    ExtensionComment.create!(task: first, user: student, recipient: first.tutor,
                             content_type: :extension, extension_weeks: 1)
    assert_equal first.id, second.all_comments.find(request.id).serialize(student).fetch(:teaching_task_id)

    [first, second].each_with_index do |task, index|
      add_auth_header_for(user: task.unit.main_convenor_user)
      get "/api/units/#{task.unit.id}/task_definitions/#{task.task_definition_id}/tasks"

      assert_equal 200, last_response.status, last_response.body
      entry = last_response_body.sole
      assert_equal 1 - index, entry['has_extensions']
      assert_equal 1 - index, entry['has_submission_requests']
    end
  end

  def test_shared_overseer_retry_uses_the_teaching_task_and_its_image
    unit = create_empty_unit
    image = FactoryBot.create(:overseer_image)
    unit.update!(assessment_enabled: true, overseer_image: image)
    definition = create_module_task(assessment_enabled: true, upload_requirements: [
                                      { 'key' => 'file0', 'name' => 'source.rb', 'type' => 'code', 'submission_history' => true }
                                    ])
    placement = place_module_task(unit, definition)
    project = unit.enrol_student(FactoryBot.create(:user, :student), nil)
    task = project.task_for_task_definition(placement)
    add_auth_header_for(user: unit.main_convenor_user)

    with_archived_overseer_assessment(task) do |assessment|
      enqueue = lambda do |task_id, _output, image_tag, *arguments|
        assert_equal task.id, task_id
        assert_equal image.tag, image_tag
        assert_equal assessment.id, arguments.last
        'queued-job-id'
      end

      AcceptOverseerJob.stub(:perform_async, enqueue) do
        put_json "/api/projects/#{project.id}/task_def_id/#{placement.id}/overseer_assessment/#{assessment.id}/trigger", {}
      end

      assert_equal 200, last_response.status, last_response.body
      assert_equal assessment.id, last_response_body['id']
      assert_equal task.module_task_id, last_response_body['task_id']
    end
  end

  def test_student_module_overseer_retry_requires_assessment_to_be_enabled
    project = create_teaching_project
    unit = project.unit
    student = project.student
    project.update!(target_grade: 1)
    definition = create_module_task(assessment_enabled: false, overseer_image: FactoryBot.create(:overseer_image), upload_requirements: [
                                      { 'key' => 'file0', 'name' => 'source.rb', 'type' => 'code', 'submission_history' => true }
                                    ])
    module_unit = definition.unit
    module_unit.update!(assessment_enabled: true)
    place_module_task(unit, definition)
    task = Task.for_module_student!(definition, student)
    add_auth_header_for(user: student)

    with_archived_overseer_assessment(task) do |assessment|
      url = "/api/projects/#{task.project_id}/task_def_id/#{definition.id}/overseer_assessment/#{assessment.id}/trigger"
      unexpected_enqueue = ->(*) { flunk 'A student rerun must honor the unit and task assessment settings' }
      AcceptOverseerJob.stub(:perform_async, unexpected_enqueue) do
        put_json url, {}
        assert_equal 403, last_response.status, last_response.body

        definition.update!(assessment_enabled: true)
        module_unit.update!(assessment_enabled: false)
        put_json url, {}
        assert_equal 403, last_response.status, last_response.body
      end

      module_unit.update!(assessment_enabled: true)
      AcceptOverseerJob.stub(:perform_async, 'queued-job-id') { put_json url, {} }
      assert_equal 200, last_response.status, last_response.body
      assert_equal assessment.id, last_response_body['id']
    end
  end

  def test_module_overseer_test_uses_the_convenors_internal_project
    definition = create_module_task(overseer_image: FactoryBot.create(:overseer_image),
                                    upload_requirements: [{ 'key' => 'file0', 'name' => 'Answer', 'type' => 'document', 'submission_history' => true }])
    unit = definition.unit
    convenor = FactoryBot.create(:user, :convenor)
    unit.employ_staff(convenor, Role.convenor)
    add_auth_header_for(user: convenor)
    url = "/api/units/#{unit.id}/task_definitions/#{definition.id}/test_overseer_assessment"

    get url
    assert_equal 200, last_response.status, last_response.body
    assert_nil last_response_body['project_id']

    file = submission_pdf
    Doubtfire::Application.config.stub(:overseer_enabled, true) { post url, { file0: file } }
    assert_equal 201, last_response.status, last_response.body
    task = Task.find(last_response_body['id'])
    assert_equal convenor.id, task.project.user_id
    assert_equal unit.id, task.project.unit_id
    assert_not task.project.enrolled?
    assert_includes AcceptSubmissionJob.jobs.pluck('args'), [task.id, convenor.id, false, true]

    get url
    assert_equal task.project_id, last_response_body['project_id']
    history_url = "/api/projects/#{task.project_id}/task_def_id/#{definition.id}/submissions/timestamps"
    get history_url
    assert_equal 200, last_response.status, last_response.body

    other_convenor = FactoryBot.create(:user, :convenor)
    unit.employ_staff(other_convenor, Role.convenor)
    add_auth_header_for(user: other_convenor)
    get history_url
    assert_equal 401, last_response.status, last_response.body

    with_archived_overseer_assessment(task) do |assessment|
      retry_url = "/api/projects/#{task.project_id}/task_def_id/#{definition.id}/overseer_assessment/#{assessment.id}/trigger"
      put_json retry_url, {}
      assert_equal 401, last_response.status, last_response.body

      add_auth_header_for(user: convenor)
      AcceptOverseerJob.stub(:perform_async, 'queued-job-id') { put_json retry_url, {} }
      assert_equal 200, last_response.status, last_response.body
      assert_equal assessment.id, last_response_body['id']
    end
  ensure
    FileUtils.rm_rf(task.student_work_dir(:new, false)) if task
  end

  def test_students_can_download_task_resources_but_cannot_download_assessment_resources
    unit = create_empty_unit
    student = FactoryBot.create(:user, :student)
    unit.enrol_student(student, unit.tutorials.first.campus)
    definition = create_module_task
    placement = place_module_task(unit, definition)
    File.binwrite(definition.task_resources, 'Student resources')
    File.binwrite(definition.task_assessment_resources, 'Assessment resources')
    url = "/api/units/#{unit.id}/task_definitions/#{placement.id}"

    add_auth_header_for(user: student)
    get "#{url}/task_resources"
    assert_equal 200, last_response.status, last_response.body
    assert_equal 'Student resources', last_response.body
    get "#{url}/task_assessment_resources"
    assert_equal 403, last_response.status, last_response.body

    add_auth_header_for(user: unit.main_convenor_user)
    get "#{url}/task_assessment_resources"
    assert_equal 200, last_response.status, last_response.body
  ensure
    if definition
      FileUtils.rm_f(definition.task_resources(false))
      FileUtils.rm_f(definition.task_assessment_resources(false))
    end
  end

  def test_rollover_keeps_the_module_source_and_reuses_a_returning_students_work
    original = create_teaching_project(target_grade: 1)
    source = create_module_task
    prompt = source.discussion_prompts.create!(content: 'Explain the commit.', priority: 2)
    placement = place_module_task(original.unit, source)
    task = original.task_for_task_definition(placement)
    task.update!(task_status: TaskStatus.complete, completion_date: Date.current)
    period = FactoryBot.create(:teaching_period)

    add_auth_header_for(user: original.unit.main_convenor_user)
    post_json "/api/units/#{original.unit_id}/rollover", { teaching_period_id: period.id }
    assert_equal 201, last_response.status, last_response.body
    assert_equal source.id, last_response_body.fetch('task_definitions').sole.fetch('module_task_definition_id')

    rolled = Unit.find(last_response_body.fetch('id'))
    copy = rolled.task_definitions.sole
    assert_not_equal placement.id, copy.id
    assert_equal source, copy.module_task_definition
    assert_empty copy.discussion_prompts
    assert_equal prompt, copy.effective_discussion_prompts.sole
    assert_empty rolled.projects

    source.update!(name: 'Git fundamentals')
    assert_equal source.name, copy.reload.name
    returning = rolled.enrol_student(original.student, nil)
    linked = returning.tasks.find_by!(task_definition: copy)
    assert_equal task.module_task_id, linked.module_task_id
    assert_equal TaskStatus.complete, linked.task_status
  end

  def test_rollover_remaps_module_dates_streams_and_prerequisites_to_the_new_unit
    unit = create_empty_unit
    stream = unit.add_tutorial_stream('Workshop', 'WS', FactoryBot.create(:activity_type))
    source = create_module_task(upload_requirements: [{ 'key' => 'file0', 'name' => 'Answer', 'type' => 'document' }])
    dependent = create_dependent_module_task(source, TaskStatus.discuss)
    placement = place_module_task(unit, dependent)
    required = placement.task_prerequisites.sole.prerequisite
    required.update!(weighting: 7, target_grade: 0, allow_student_skill_selection: true, submission_opens_on: unit.start_date.to_date + 1.week)
    required.grade_due_dates.create!(target_grade: 2, target_due_date: unit.start_date + 5.weeks)
    local = FactoryBot.create(:task_definition, unit: unit, abbreviation: 'LOCAL', target_grade: 1, outcome_count: 0)
    lab = FactoryBot.create(:task_definition, unit: unit, abbreviation: 'LAB', target_grade: 1, outcome_count: 0)
    local.task_prerequisites.create!(prerequisite: lab, task_status_id: TaskStatus.complete.id)
    add_legacy_module_prerequisite(local, placement)

    start_date = unit.start_date.to_date + 20.weeks
    rolled = unit.rollover(nil, start_date, start_date + 14.weeks, 'GITLAB')
    assert_equal 4, rolled.task_definitions.count
    copied = rolled.task_definitions.find_by!(module_task_definition: dependent)
    copied_required = rolled.task_definitions.find_by!(module_task_definition: source)
    copied_local = rolled.task_definitions.find_by!(abbreviation: local.abbreviation)
    assert_nil copied_local.module_task_definition_id
    assert_equal rolled.task_definitions.find_by!(abbreviation: 'LAB'), copied_local.task_prerequisites.sole.prerequisite
    assert_includes local.reload.prerequisites, placement
    assert_equal copied_required, copied.task_prerequisites.sole.prerequisite
    assert_equal TaskStatus.discuss.id, copied.task_prerequisites.sole.task_status_id
    assert_equal required.weighting, copied_required.weighting
    assert_equal required.target_grade, copied_required.target_grade
    assert_predicate copied_required, :allow_student_skill_selection?
    assert_equal rolled.tutorial_streams.find_by!(abbreviation: stream.abbreviation), copied_required.tutorial_stream
    assert_equal start_date + 1.week, copied_required.submission_opens_on
    assert_equal start_date + 5.weeks, copied_required.grade_due_dates.sole.target_due_date.to_date
    assert_equal required.due_date.to_date + 20.weeks, copied_required.due_date.to_date
  end

  def test_csv_keeps_local_prerequisites_when_importing_a_renamed_module_task
    source = create_module_task
    original = create_empty_unit
    placement = place_module_task(original, source)
    local = FactoryBot.create(:task_definition, unit: original, abbreviation: 'LAB', target_grade: 0, outcome_count: 0)
    dependent = FactoryBot.create(:task_definition, unit: original, abbreviation: 'REPORT', target_grade: 1, outcome_count: 0)
    dependent.task_prerequisites.create!(prerequisite: local, task_status_id: TaskStatus.complete.id)
    csv = TaskDefinition.to_csv(original, [dependent, placement, local])
    reference = JSON.parse(CSV.parse(csv, headers: true).first['task_prerequisites']).sole
    assert_not reference.key?('module_task_definition_id')

    source.update!(abbreviation: 'GIT2')
    destination = create_empty_unit
    FactoryBot.create(:task_definition, unit: destination, abbreviation: 'GIT1', target_grade: 0, outcome_count: 0)
    result = import_task_csv(destination, csv)
    assert_empty result[:errors], result
    assert_equal 3, result[:success].size
    imported = destination.task_definitions.find_by!(abbreviation: 'REPORT')
    imported_placement = destination.task_definitions.find_by!(module_task_definition: source)
    imported_local = destination.task_definitions.find_by!(abbreviation: 'LAB')
    assert_equal 'GIT2', imported_placement.abbreviation
    assert_equal imported_local, imported.task_prerequisites.sole.prerequisite
    assert_equal TaskStatus.complete.id, imported.task_prerequisites.sole.task_status_id
  end

  def test_csv_module_conflict_preserves_the_existing_dependent_and_its_prerequisites
    source = create_module_task
    original = create_empty_unit
    placement = place_module_task(original, source)
    dependent = FactoryBot.create(:task_definition, unit: original, abbreviation: 'REPORT', target_grade: 1, outcome_count: 0)
    add_legacy_module_prerequisite(dependent, placement)
    rows = CSV.parse(TaskDefinition.to_csv(original, [dependent, placement]), headers: true)

    destination = create_empty_unit
    FactoryBot.create(:task_definition, unit: destination, abbreviation: 'GIT1', target_grade: 0, outcome_count: 0)
    existing = FactoryBot.create(:task_definition, unit: destination, abbreviation: 'REPORT', target_grade: 1, outcome_count: 0)
    previous = FactoryBot.create(:task_definition, unit: destination, abbreviation: 'LAB', target_grade: 0, outcome_count: 0)
    requirement = existing.task_prerequisites.create!(prerequisite: previous, task_status_id: TaskStatus.discuss.id)
    original_name = existing.name

    # Earlier exports included the source ID on the placement row only.
    legacy = [{ abbreviation: 'GIT1', task_status_id: TaskStatus.complete.id }].to_json
    [rows[0]['task_prerequisites'], legacy].each do |references|
      rows[0]['task_prerequisites'] = references
      result = import_task_csv(destination, rows.to_csv)
      assert_empty result[:success], result
      assert_equal 2, result[:errors].size, result
      assert_includes result[:errors].pluck(:message).join, 'REPORT: module prerequisite GIT1'
      assert_equal original_name, existing.reload.name
      assert_equal requirement, existing.task_prerequisites.sole
    end
  end

  def test_partial_csv_rejects_module_prerequisites_by_source_id_or_placement_abbreviation
    source = create_module_task
    original = create_empty_unit
    placement = place_module_task(original, source)
    dependent = FactoryBot.create(:task_definition, unit: original, abbreviation: 'REPORT', target_grade: 1, outcome_count: 0)
    add_legacy_module_prerequisite(dependent, placement)
    rows = CSV.parse(TaskDefinition.to_csv(original, [dependent]), headers: true)
    reference = JSON.parse(rows[0]['task_prerequisites']).sole
    assert_equal source.id, reference.fetch('module_task_definition_id')
    destination = create_empty_unit

    result = import_task_csv(destination, rows.to_csv)
    assert_includes result[:errors].sole[:message], 'REPORT: module prerequisite GIT1'
    assert_empty destination.task_definitions.reload

    placed = place_module_task(destination, source)
    [reference, reference.except('module_task_definition_id')].each do |entry|
      rows[0]['task_prerequisites'] = [entry].to_json
      result = import_task_csv(destination, rows.to_csv)
      assert_empty result[:success]
      assert_includes result[:errors].sole[:message], 'REPORT: module prerequisite GIT1'
      assert_equal [placed], destination.task_definitions.reload.to_a
    end
  end

  def test_only_the_active_teaching_project_can_start_or_finish_a_shared_scorm_attempt
    past, current = scorm_teaching_tasks
    past.unit.update!(active: false)
    past_url = "/api/projects/#{past.project_id}/task_def_id/#{past.task_definition_id}/test_attempts"
    current_url = "/api/projects/#{current.project_id}/task_def_id/#{current.task_definition_id}/test_attempts"
    add_auth_header_for(user: past.student)
    post_json past_url, {}
    assert_equal 403, last_response.status, last_response.body
    assert_empty current.related_test_attempts

    post_json current_url, {}
    assert_equal 201, last_response.status, last_response.body
    attempt = TestAttempt.find(last_response_body.fetch('id'))
    url = "/api/test_attempts/#{attempt.id}"
    data = { 'cmi.completion_status' => 'completed', 'cmi.score.scaled' => '0.5' }
    completion = { cmi_datamodel: data.to_json, terminated: true }.to_json
    patch "#{url}?project_id=#{past.project_id}", '{}'
    assert_equal 403, last_response.status, last_response.body
    patch "#{url}?project_id=#{past.project_id}", completion
    assert_equal 403, last_response.status, last_response.body
    patch url, completion
    assert_equal 403, last_response.status, last_response.body
    patch "#{url}?project_id=#{create_teaching_project(past.student).id}", completion
    assert_equal 403, last_response.status, last_response.body
    assert_not attempt.reload.terminated
    assert_not attempt.completion_status
    assert_nil attempt.scorm_comment

    patch "#{url}?project_id=#{current.project_id}", completion
    assert_equal 200, last_response.status, last_response.body
    assert_predicate attempt.reload, :terminated?
    assert_equal User.system, attempt.scorm_comment.user
    assert_equal 'scorm_result', attempt.scorm_comment.source
    get past_url
    assert_equal 200, last_response.status, last_response.body
    assert_equal [attempt.id], last_response_body.pluck('id')
    get "#{url}/review"
    assert_equal 200, last_response.status, last_response.body
    assert_equal 'review', JSON.parse(last_response_body.fetch('cmi_datamodel')).fetch('cmi.mode')
  end

  def test_archived_scorm_attempts_are_reviewable_but_staff_must_manage_them_from_an_active_project
    past, current = scorm_teaching_tasks
    staff = past.unit.main_convenor_user
    current.unit.employ_staff(staff, Role.convenor)
    attempt = TestAttempt.create!(task: current.module_task)
    attempt.update!(cmi_datamodel: { 'cmi.completion_status' => 'completed', 'cmi.score.scaled' => '0.5' }.to_json, terminated: true)
    past.unit.update!(archived: true)
    url = "/api/test_attempts/#{attempt.id}"
    add_auth_header_for(user: staff)
    get "#{url}/review"
    assert_equal 200, last_response.status, last_response.body
    [url, "#{url}?project_id=#{past.project_id}", "#{url}?project_id=#{current.module_task.project_id}"].each do |endpoint|
      patch endpoint, { success_status: true }
      assert_equal 403, last_response.status, last_response.body
      delete endpoint
      assert_equal 403, last_response.status, last_response.body
    end
    assert_not attempt.reload.success_status

    patch url, { project_id: current.project_id, success_status: true }
    assert_equal 200, last_response.status, last_response.body
    assert_predicate attempt.reload, :success_status?
    delete "#{url}?project_id=#{current.project_id}"
    assert_predicate last_response, :successful?, last_response.body
    assert_not TestAttempt.exists?(attempt.id)
  end

  def test_scorm_extension_requests_and_assessments_require_a_live_placement
    past, current = scorm_teaching_tasks
    request = past.apply_for_scorm_extension(past.student, 'Please allow another attempt.')
    past.unit.update!(active: false)
    past_url = "/api/projects/#{past.project_id}/task_def_id/#{past.task_definition_id}"
    current_url = "/api/projects/#{current.project_id}/task_def_id/#{current.task_definition_id}"
    add_auth_header_for(user: past.student)
    post_json "#{past_url}/request_scorm_extension", { comment: 'One more try.' }
    assert_equal 403, last_response.status, last_response.body
    add_auth_header_for(user: past.unit.main_convenor_user)
    post_json "#{past_url}/request_scorm_extension", { comment: 'Grant a new attempt.' }
    assert_equal 403, last_response.status, last_response.body
    [true, false].each do |granted|
      put_json "#{past_url}/assess_scorm_extension/#{request.id}", { granted: granted }
      assert_equal 403, last_response.status, last_response.body
    end
    assert_not request.reload.assessed?
    assert_equal 0, current.module_task.reload.scorm_extensions

    add_auth_header_for(user: current.student)
    post_json "#{current_url}/request_scorm_extension", { comment: 'Please allow another attempt.' }
    assert_equal 201, last_response.status, last_response.body
    request_id = last_response_body.fetch('id')
    add_auth_header_for(user: current.unit.main_convenor_user)
    put_json "#{current_url}/assess_scorm_extension/#{request_id}", { granted: true }
    assert_equal 200, last_response.status, last_response.body
    assert_equal 1, current.module_task.reload.scorm_extensions
  end

  def test_inactive_scorm_requests_do_not_create_module_progress
    project = create_teaching_project(target_grade: 1)
    definition = create_module_task(scorm_enabled: true, scorm_attempt_limit: 1)
    placement = place_module_task(project.unit, definition)
    project.unit.update!(active: false)
    url = "/api/projects/#{project.id}/task_def_id/#{placement.id}"
    add_auth_header_for(user: project.student)
    post_json "#{url}/test_attempts", {}
    assert_equal 403, last_response.status, last_response.body
    post_json "#{url}/request_scorm_extension", { comment: 'One more try.' }
    assert_equal 403, last_response.status, last_response.body
    assert_not project.tasks.exists?(task_definition: placement)
    assert_not definition.unit.projects.exists?(user: project.student)
  end

  def test_assessment_csv_counts_shared_activity_in_the_teaching_unit_that_recorded_it
    first, second = module_reporting_tasks
    assert first.trigger_transition(trigger: 'ready_for_feedback', by_user: first.student)
    first.add_discussed_comment(first.tutor)
    assert first.trigger_transition(trigger: 'complete', by_user: first.tutor)
    assert second.reload.complete?

    standalone = first.project.task_for_task_definition(FactoryBot.create(:task_definition, unit: first.unit, outcome_count: 0))
    standalone.add_discussed_comment(first.tutor)
    standalone.add_status_comment(first.tutor, TaskStatus.discuss)
    first.unit.update!(active: false)

    rows = CSV.parse(first.unit.times_tasks_have_been_assessed, headers: true).index_by { |row| row['Task ID'].to_i }
    columns = %w[ready_for_feedback complete discussed_in_class complete_manual ready_for_feedback_reached_tutor]
    assert_equal %w[1 1 1 1 1], rows.fetch(first.id).values_at(*columns)
    assert_equal %w[1 1], rows.fetch(standalone.id).values_at('discussed_in_class', 'discuss_manual')
    mirrored = CSV.parse(second.unit.times_tasks_have_been_assessed, headers: true).first
    assert_equal %w[0 0 0 0 0], mirrored.values_at(*columns)
  end

  def test_tutor_csv_counts_the_assessment_where_it_was_made_even_if_submitted_elsewhere
    first, second = module_reporting_tasks
    assert first.trigger_transition(trigger: 'ready_for_feedback', by_user: first.student)
    assert second.reload.trigger_transition(trigger: 'complete', by_user: second.tutor)
    assert_equal 1, first.reload.times_assessed
    assert_equal 1, second.reload.times_assessed

    assert_equal 0, CSV.parse(first.unit.tutor_assessment_csv, headers: true).first.fetch('Total Tasks Assessed').to_f
    assert_equal 1, CSV.parse(second.unit.tutor_assessment_csv, headers: true).first.fetch('Total Tasks Assessed').to_f
  end

  def test_shared_legacy_overseer_run_matches_only_one_status_across_teaching_units
    first, second = module_reporting_tasks
    history = FactoryBot.create(:submission_history, task: first.module_task)
    FactoryBot.create(:overseer_assessment, submission_history: history, result_task_status: 'complete', status: :passed)
    first.add_status_comment(first.tutor, TaskStatus.complete, source: nil)
    travel 2.minutes do
      second.add_status_comment(second.tutor, TaskStatus.complete, source: nil)
      first.add_status_comment(first.tutor, TaskStatus.fix_and_resubmit, source: nil)
      first.add_text_comment(first.tutor, '**Automated comment**: Some tests did not pass.', source: nil)
    end

    columns = %w[complete_automated complete_manual fix_and_resubmit_automated]
    assert_equal %w[1 0 1], CSV.parse(first.unit.times_tasks_have_been_assessed, headers: true).first.values_at(*columns)
    assert_equal %w[0 1 0], CSV.parse(second.unit.times_tasks_have_been_assessed, headers: true).first.values_at(*columns)
  end

  def test_shared_automatic_status_counts_only_in_the_teaching_unit_that_recorded_it
    first, second = module_reporting_tasks
    first.add_status_comment(User.system, TaskStatus.complete, source: :overseer_passed)
    second.add_status_comment(second.tutor, TaskStatus.complete)
    first.add_status_comment(User.system, TaskStatus.fix_and_resubmit, source: :overseer_failed)
    first.add_system_comment(:overseer_failed)

    columns = %w[complete_automated complete_manual fix_and_resubmit_automated fix_and_resubmit]
    assert_equal %w[1 0 1 1], CSV.parse(first.unit.times_tasks_have_been_assessed, headers: true).first.values_at(*columns)
    assert_equal %w[0 1 0 0], CSV.parse(second.unit.times_tasks_have_been_assessed, headers: true).first.values_at(*columns)
  end

  def test_weekly_summaries_attribute_shared_feedback_to_its_teaching_unit
    first, second = module_reporting_tasks
    student = first.student
    tutor = first.tutor
    travel_to(8.days.ago) { first.add_text_comment(tutor, 'Last week we covered branches.') }
    first.add_text_comment(student, 'Which branch should I use?')
    first.add_text_comment(tutor, 'Create a feature branch.')
    first.add_discussed_comment(tutor)
    first.task_engagements.create!(engagement: TaskStatus.ready_for_feedback.name, engagement_time: Time.current)
    first.task_engagements.create!(engagement: TaskStatus.fix_and_resubmit.name, engagement_time: Time.current)

    [first, second].each do |task|
      unit = task.unit
      convenor = unit.staff.find_by!(role: Role.convenor).user
      [student, tutor, convenor].each do |recipient|
        settings = NotificationSetting.for(recipient)
        settings.update!(channels: settings.channels.merge('weekly_summary' => ['in_app']))
      end
      unit.create_weekly_summary_notifications({ week_start: 7.days.ago, week_end: 1.minute.from_now })
      summaries = Notification.where(unit: unit, kind: 'weekly_summary').index_by(&:recipient_id)
      student_data = summaries.fetch(student.id).weekly_summary_data
      tutor_data = summaries.fetch(tutor.id).weekly_summary_data
      convenor_data = summaries.fetch(convenor.id).weekly_summary_data
      tutorial = convenor_data.fetch('tutorial_streams').sole.fetch('tutors').sole
      assert_equal (task == first ? [2, 1, 2] : [0, 0, 0]), student_data.values_at('unit_comments', 'sent_comments', 'received_comments')
      assert_equal (task == first ? [1, 1, 1] : [0, 0, 0]), tutor_data.values_at('sent_comments', 'received_comments', 'discussed_tasks')
      assert_equal (task == first ? [3, 2, 1] : [0, 0, 0]), tutorial.values_at('total_comments', 'weekly_comments', 'weekly_discussions')
      assert_equal (task == first ? [1, 1] : [0, 0]), tutorial.values_at('total_assessments', 'weekly_assessments')
    end
  end

  def test_overflow_claim_is_extended_only_by_the_claimants_feedback_in_that_teaching_unit
    student = FactoryBot.create(:user, :student)
    tutor = FactoryBot.create(:user, :tutor)
    definition = create_module_task
    first, second = Array.new(2) do
      project = create_teaching_project(student, target_grade: 1)
      role = project.unit.employ_staff(tutor, Role.tutor)
      task = project.task_for_task_definition(place_module_task(project.unit, definition))
      OverflowTaskClaim.create!(task: task, claimed_by_unit_role: role, created_at: 31.minutes.ago)
      task
    end
    assert_equal first.module_task_id, second.module_task_id

    feedback = travel_to(6.minutes.ago) { first.add_text_comment(tutor, 'Please explain the merge conflict.') }
    assert_equal first.module_task_id, feedback.task_id
    second.add_text_comment(second.unit.main_convenor_user, 'Please include the commit history.')
    assert_nil second.reload.active_overflow_task_claim

    other_tutor = FactoryBot.create(:user, :tutor)
    first.unit.employ_staff(other_tutor, Role.tutor).update!(can_mark_overflow_tasks: true)
    endpoint = "/api/projects/#{first.project_id}/task_def_id/#{first.task_definition_id}/claim_overflow_task"
    add_auth_header_for(user: other_tutor)
    post endpoint
    assert_equal 409, last_response.status, last_response.body

    travel 25.minutes do
      post endpoint
      assert_equal 201, last_response.status, last_response.body
    end
  end

  def test_moderation_uses_only_feedback_from_the_originating_teaching_task
    student = FactoryBot.create(:user, :student)
    tutor = FactoryBot.create(:user, :tutor)
    definition = create_module_task
    first, second = Array.new(2) do
      project = create_teaching_project(student, target_grade: 1)
      unit = project.unit
      tutorial = unit.tutorials.first
      tutorial.update!(unit_role: unit.employ_staff(tutor, Role.tutor))
      project.enrol_in(tutorial)
      task = project.task_for_task_definition(place_module_task(unit, definition))
      ModeratedTask.create!(task: task, task_definition: task.task_definition, assessor_id: tutor.id,
                            state: :open, moderation_type: :random_sample)
      task
    end
    assert_equal first.module_task_id, second.module_task_id

    feedback = travel_to(20.minutes.ago) { first.add_text_comment(tutor, 'Good explanation of the merge conflict.') }
    assert_equal first.module_task_id, feedback.task_id
    RefreshModerationFeedbackTimestampsJob.new.perform
    assert_equal feedback.created_at, first.reload.last_tutor_feedback_at
    assert_nil second.reload.last_tutor_feedback_at
    assert_nil first.module_task.reload.last_tutor_feedback_at

    # Only historical changes from this teaching unit need the follow-up check.
    first.add_status_comment(tutor, TaskStatus.fix_and_resubmit, source: nil)
    status = second.add_status_comment(tutor, TaskStatus.complete)
    first.add_text_comment(tutor, '**Automated comment**: Some tests did not pass.', source: nil)
    first.add_status_comment(User.system, TaskStatus.fix_and_resubmit, source: :overseer_failed)
    first.add_system_comment(:overseer_failed)
    RefreshModerationFeedbackTimestampsJob.new.perform
    assert_equal feedback.created_at, first.reload.last_tutor_feedback_at
    assert_equal status.created_at, second.reload.last_tutor_feedback_at

    add_auth_header_for(user: first.unit.main_convenor_user)
    get "/api/units/#{first.unit.id}/tasks/moderation"
    assert_equal 200, last_response.status, last_response.body
    assert_equal [first.id], last_response_body.pluck('id')

    add_auth_header_for(user: second.unit.main_convenor_user)
    get "/api/units/#{second.unit.id}/tasks/moderation"
    assert_equal 200, last_response.status, last_response.body
    assert_empty last_response_body
    travel 16.minutes do
      get "/api/units/#{second.unit.id}/tasks/moderation"
      assert_equal 200, last_response.status, last_response.body
      assert_equal [second.id], last_response_body.pluck('id')
    end
  end

  private

  def module_reporting_tasks
    student = FactoryBot.create(:user, :student)
    tutor = FactoryBot.create(:user, :tutor)
    definition = create_module_task
    Array.new(2) do
      project = create_teaching_project(student, target_grade: 1)
      unit = project.unit
      stream = FactoryBot.create(:tutorial_stream, unit: unit)
      tutorial = unit.tutorials.first
      tutorial.update!(tutorial_stream: stream, unit_role: unit.employ_staff(tutor, Role.tutor))
      project.enrol_in(tutorial)
      project.task_for_task_definition(place_module_task(unit, definition, settings: placement_settings.merge(tutorial_stream: stream)))
    end
  end

  def scorm_teaching_tasks
    first = create_teaching_project(target_grade: 1)
    second = create_teaching_project(first.student, target_grade: 1)
    definition = create_module_task(scorm_enabled: true, scorm_attempt_limit: 1, scorm_allow_review: true)
    [first, second].map do |project|
      project.task_for_task_definition(place_module_task(project.unit, definition))
    end
  end

  def module_tasks_with_claim
    first = create_teaching_project(target_grade: 1)
    second = create_teaching_project(first.student, target_grade: 1)
    definition = create_module_task(upload_requirements: [{ 'key' => 'file0', 'name' => 'Answer', 'type' => 'document' }])
    base, higher = module_skill_levels
    definition.task_definition_skill_mappings.create!(skill: base.skill, skill_level: base)
    placement = place_module_task(first.unit, definition)
    placement.update!(allow_student_skill_selection: true)
    other = place_module_task(second.unit, definition)
    task = first.task_for_task_definition(placement)
    claims = [{ 'skill_level_id' => higher.id, 'justification' => 'I resolved conflicting edits on two branches.' }]
    task.with_student_claims(first.student, claims) { task.create_submission_and_trigger_state_change(first.student) }
    [task, second.tasks.find_by!(task_definition: other), base, higher]
  end

  def assert_module_skill_progress(progress, task, claim)
    assert_equal task.id, progress.fetch('task_id')
    assert_equal task.task_definition_id, progress.fetch('task_definition_id')
    evidence = progress.fetch('evidence').sole
    assert_equal claim.id, evidence.fetch('evidence_id')
    assert evidence.fetch('endorsed_at')
  end

  def run_module_overseer_step(task, step, pass:)
    with_archived_overseer_assessment(task, status: :pre_queued) do |assessment|
      job = AcceptOverseerJob.new
      result = assessment.overseer_step_results.create!(overseer_step: step, pass: pass)
      job.stub(:ensure_docker_image_present, nil) do
        job.stub(:run_overseer_step, result) do
          job.perform(task.id, assessment.output_path, 'test-image', assessment.submission_zip_file_name,
                      task.task_definition.task_assessment_resources, assessment.submission_timestamp, assessment.id)
        end
      end
      assessment.reload
    end
  end

  def with_archived_overseer_assessment(task, status: :passed)
    history = FactoryBot.create(:submission_history, task: task.shared_work_task)
    done_path = task.zip_file_path_for_done_task
    FileUtils.mkdir_p([history.output_path, File.dirname(done_path)])
    Zip::File.open(history.archive_file_name, create: true) do |zip|
      zip.get_output_stream("#{history.submission_entry_prefix}000-code.rb") { |entry| entry.write('Archived submission') }
    end
    FileUtils.cp(history.archive_file_name, done_path)
    yield FactoryBot.create(:overseer_assessment, submission_history: history, status: status)
  ensure
    FileUtils.rm_f(history.archive_file_name) if history
    FileUtils.rm_f(done_path) if done_path
  end

  def create_empty_unit
    FactoryBot.create(:unit, with_students: false, task_count: 0, outcome_count: 0)
  end

  def import_task_csv(unit, csv)
    Tempfile.create(['task-definitions', '.csv']) do |file|
      file.write(csv)
      file.flush
      unit.import_tasks_from_csv(file.path)
    end
  end

  def create_teaching_project(student = FactoryBot.create(:user, :student), target_grade: nil)
    unit = create_empty_unit
    unit.enrol_student(student, unit.tutorials.first.campus).tap do |project|
      project.update!(target_grade: target_grade) if target_grade
    end
  end

  def place_module_task(unit, definition, settings: placement_settings)
    ModuleTaskPlacement.add!(unit: unit, definition: definition, settings: settings)
  end

  def add_legacy_module_prerequisite(task, placement)
    # Reproduce a teaching unit saved before module prerequisites were restricted.
    task.task_prerequisites.build(prerequisite: placement, task_status_id: TaskStatus.complete.id).save!(validate: false)
  end

  def submission_pdf
    Rack::Test::UploadedFile.new(Rails.root.join('test_files/submissions/1.2P.pdf'), 'application/pdf')
  end

  def module_skill_levels
    framework = SkillFramework.create!(code: 'BRANCH', name: 'Version control', version: '1')
    skill = framework.skills.create!(code: 'MERGE', name: 'Merge changes')
    [skill.skill_levels.create!(rank: 1, name: 'Assist'), skill.skill_levels.create!(rank: 2, name: 'Apply')]
  end

  def create_module_task(**attributes)
    unit = Unit.create!(name: 'Git basics', code: 'GIT', description: 'Git basics', learning_module: true, active: false)
    unit.task_definitions.create!({ name: 'Intro to Git', abbreviation: 'GIT1', upload_requirements: [] }.merge(attributes))
  end

  def create_dependent_module_task(prerequisite, required_status)
    dependent = prerequisite.unit.task_definitions.create!(name: 'Git branches', abbreviation: 'GIT2', upload_requirements: [])
    dependent.task_prerequisites.create!(prerequisite: prerequisite, task_status_id: required_status.id)
    dependent
  end

  def create_definition_via_api(module_id, name, abbreviation)
    post_json "/api/units/#{module_id}/task_definitions/",
              { task_def: { name: name, abbreviation: abbreviation, description: '', restrict_status_updates: false, plagiarism_warn_pct: 50, max_quality_pts: 0 } }
    assert_equal 201, last_response.status, last_response.body
    assert_nil last_response_body['target_date']
    assert_nil last_response_body['target_grade']
    last_response_body['id']
  end

  def placement_settings(target_date: Date.current + 1.week, due_date: Date.current + 1.week)
    {
      target_grade: 1,
      weighting: 4,
      start_date: (Date.current - 1.week).iso8601,
      target_date: target_date.iso8601,
      due_date: due_date.iso8601
    }
  end
end
