require 'test_helper'

class StudentSkillClaimsApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper
  include TestHelpers::TestFileHelper

  def setup
    unit = FactoryBot.create(:unit, student_count: 1, task_count: 1)
    project = unit.active_projects.first
    @tutor = unit.main_convenor_user
    @definition = unit.task_definitions.first
    uploads = [{ 'key' => 'file0', 'name' => 'Kite model', 'type' => 'code' }]
    @definition.update!(allow_student_skill_selection: true, upload_requirements: uploads, requires_discussion: false,
                        start_date: 1.week.ago, target_date: 1.week.from_now, due_date: 2.weeks.from_now)
    @task = project.task_for_task_definition(@definition)
    @path = "/api/projects/#{project.id}/task_def_id/#{@definition.id}"
    @review_path = "#{@path}/skill_claim_review"
    @framework = SkillFramework.create!(code: 'KITES', name: 'Kite Workshop', version: '1')
    skill = @framework.skills.create!(code: 'GLIDE', name: 'Kite tuning')
    @base = skill.skill_levels.create!(rank: 1, name: 'Launch')
    @higher = skill.skill_levels.create!(rank: 3, name: 'Glide')
    extra = @framework.skills.create!(code: 'WIND', name: 'Wind measurement')
    @extra = extra.skill_levels.create!(rank: 2, name: 'Read wind speed')
    @definition.task_definition_skill_mappings.create!(skill: skill, skill_level: @base)
    @claims = [
      { skill_level_id: @higher.id, justification: 'I adjusted the bridle for a steady glide.' },
      { skill_level_id: @extra.id, justification: 'I measured gusts with the wind meter.' }
    ]
    add_auth_header_for(user: project.student)
  end

  def test_student_can_see_task_levels_before_creating_a_submission
    definition = FactoryBot.create(:task_definition, unit: @task.unit, outcome_count: 0)
    definition.task_definition_skill_mappings.create!(skill: @base.skill, skill_level: @base)

    assert_no_difference 'Task.count' do
      get "/api/projects/#{@task.project_id}/task_def_id/#{definition.id}/submission_details"
    end
    assert_equal 200, last_response.status, last_response_body
    progress = last_response_body.fetch('skill_progress')
    assert_equal @base.id, progress.fetch('skills').sole.fetch('id')
    assert_empty progress.fetch('evidence')
  end

  def test_student_task_progress_distinguishes_batch_awards_from_unreviewed_claims
    submit_claims
    get "#{@path}/submission_details"
    progress = last_response_body.fetch('skill_progress')
    assert_equal @base.id, progress.fetch('skills').sole.fetch('id')
    assert_equal [@higher.id, @extra.id].sort, progress.fetch('evidence').pluck('id').sort

    assert_empty batch_feedback('Complete')
    get "#{@path}/submission_details"
    progress = last_response_body.fetch('skill_progress')
    assert_equal 'complete', progress.fetch('status')
    awarded, pending = progress.fetch('evidence').partition { |row| row['endorsed_at'] }
    assert_equal @base.id, awarded.sole.fetch('id')
    assert_equal last_response_body.fetch('skill_claims').pluck('id').sort, pending.pluck('evidence_id').sort

    sign_off_claims
    get "#{@path}/submission_details"
    evidence = last_response_body.fetch('skill_progress').fetch('evidence')
    assert_equal [@higher.id, @extra.id].sort, evidence.pluck('id').sort
    assert evidence.pluck('endorsed_at').all?
    add_auth_header_for(user: @tutor)
    get "#{@path}/submission_details"
    assert_equal 200, last_response.status, last_response_body
    assert_not last_response_body.key?('skill_progress')
    assert_equal 2, last_response_body.fetch('skill_claims').size
  end

  def test_project_progress_distinguishes_student_claims_from_previous_task_mappings
    upload_files('ready_for_feedback', [@claims.last])
    assert_equal 201, last_response.status, last_response_body
    @definition.task_definition_skill_mappings.destroy_all

    get "/api/projects/#{@task.project_id}/skill_progress"
    assert_equal 200, last_response.status, last_response_body
    progress = last_response_body.fetch('tasks').sole
    assert_empty progress.fetch('skills')
    evidence = progress.fetch('evidence').index_by { |row| row.fetch('id') }
    assert_equal false, evidence.fetch(@base.id).fetch('student_selected')
    assert_equal true, evidence.fetch(@extra.id).fetch('student_selected')
    assert_not evidence.fetch(@extra.id).key?('justification')
  end

  def test_unit_suggestions_include_other_tasks_even_without_a_unit_definition
    other_task = FactoryBot.create(:task_definition, unit: @task.unit, outcome_count: 0)
    other_task.task_definition_skill_mappings.create!(skill: @extra.skill, skill_level: @extra)

    get "#{@path}/skill_claim_options"
    assert_equal 200, last_response.status, last_response_body
    assert_equal [@base.skill_id, @extra.skill_id].sort, last_response_body.fetch('unit_skill_ids').sort
    assert_empty last_response_body.fetch('course_skill_ids')
    assert_empty last_response_body.fetch('previous_claims')
    assert_includes last_response_body.fetch('allowed_level_ids'), @extra.id
  end

  def test_student_skill_selection_requires_a_file_upload
    assert_not @definition.update(upload_requirements: [])
    assert @definition.errors[:upload_requirements].present?
    @definition.update!(allow_student_skill_selection: false, upload_requirements: [])
    assert_not @definition.update(allow_student_skill_selection: true)

    get "#{@path}/skill_claim_options"
    assert_equal 403, last_response.status
    put_json @path, { trigger: 'ready_for_feedback', skill_claims: @claims }
    assert_equal 422, last_response.status
    assert_empty @task.skill_evidences

    put_json @path, { trigger: 'ready_for_feedback' }
    assert_equal 200, last_response.status, last_response_body
    assert_equal @base, @task.skill_evidences.current.sole.skill_level
  end

  def test_unit_targets_take_priority_over_enrolled_course_suggestions
    definition = link_curriculum
    definition.unit_definition_skill_requirements.create!(skill: @extra.skill, skill_level: @extra)
    course = definition.courses.create!(code: 'KITE', name: 'Kite Studies', version: 'v1', kind: 'degree')
    course.course_frameworks.create!(skill_framework: @framework)
    tail = @framework.skills.create!(code: 'TAIL', name: 'Tail design')
    level = tail.skill_levels.create!(rank: 1, name: 'Balance')
    course.course_skill_requirements.create!(skill: tail, skill_level: level)
    course.course_skill_requirements.create!(skill: @extra.skill, skill_level: @extra)

    get "#{@path}/skill_claim_options"
    assert_equal 200, last_response.status, last_response_body
    assert_equal [@base.skill_id, @extra.skill_id].sort, last_response_body.fetch('unit_skill_ids').sort
    assert_empty last_response_body.fetch('course_skill_ids')
    assert_includes last_response_body.fetch('allowed_level_ids'), level.id

    course.course_enrolments.create!(user: @task.student)
    get "#{@path}/skill_claim_options"
    assert_equal [tail.id], last_response_body.fetch('course_skill_ids')
    assert_includes last_response_body.fetch('unit_skill_ids'), @extra.skill_id
  end

  def test_student_options_and_submission_use_the_same_exclusive_caps
    definition = link_curriculum
    course = definition.courses.create!(code: 'KITE', name: 'Kite Studies', version: 'v1', kind: 'degree', student_claim_cap: 5)
    fourth = @higher.skill.skill_levels.create!(name: 'Sail', rank: 4)
    fifth = @higher.skill.skill_levels.create!(name: 'Soar', rank: 5)

    get "#{@path}/skill_claim_options"
    assert_equal 200, last_response.status, last_response_body
    options = last_response_body.fetch('allowed_level_ids')
    assert_includes options, fourth.id
    assert_not_includes options, fifth.id
    assert_not_includes options, @base.id
    assert_includes options, @higher.id
    upload_files('ready_for_feedback', [@claims.first.merge(skill_level_id: fifth.id)])
    assert_equal 422, last_response.status
    assert_empty @task.skill_evidences

    submit_claims
    previous = @task.skill_evidences.current.ids.sort
    definition.update!(student_claim_cap: 4)
    course.student_skill_caps.create!(skill: @extra.skill, cap: 2)
    get "#{@path}/skill_claim_options"
    options = last_response_body.fetch('allowed_level_ids')
    assert_not_includes options, fourth.id
    assert_not_includes options, @extra.id
    assert_includes options, @higher.id
    upload_files('ready_for_feedback', @claims)
    assert_equal 422, last_response.status
    assert_equal previous, @task.skill_evidences.current.ids.sort

    definition.student_skill_caps.create!(skill: @base.skill, cap: 1)
    upload_files('ready_for_feedback')
    assert_equal 201, last_response.status
    assert_equal @base, @task.skill_evidences.current.sole.skill_level
  end

  def test_shared_units_use_matching_enrolments_or_the_strictest_linked_limit
    definition = link_curriculum
    degree = definition.courses.create!(code: 'KITE', name: 'Kite Studies', version: 'v1', kind: 'degree', student_claim_cap: 4)
    major = definition.courses.create!(code: 'WIND', name: 'Wind Studies', version: 'v1', kind: 'major', student_claim_cap: 3)
    get "#{@path}/skill_claim_options"
    assert_not_includes last_response_body.fetch('allowed_level_ids'), @higher.id

    degree.course_enrolments.create!(user: @task.student)
    get "#{@path}/skill_claim_options"
    assert_includes last_response_body.fetch('allowed_level_ids'), @higher.id

    major.course_enrolments.create!(user: @task.student)
    get "#{@path}/skill_claim_options"
    assert_not_includes last_response_body.fetch('allowed_level_ids'), @higher.id
  end

  def test_admin_can_clear_caps_and_invalid_limits_roll_back_changes
    definition = link_curriculum
    add_auth_header_for(user: FactoryBot.create(:user, :admin))
    url = "/api/unit_definitions/#{definition.id}"
    limits = { student_claim_cap: 5, student_skill_caps: [{ skill_id: @extra.skill_id, cap: 3 }] }
    put_json url, { unit_definition: limits }
    assert_equal 200, last_response.status, last_response_body
    assert_equal 5, last_response_body.fetch('student_claim_cap')
    assert_equal 3, last_response_body.fetch('student_skill_caps').sole.fetch('cap')

    put_json url, { unit_definition: { student_claim_cap: 4, student_skill_caps: [{ skill_id: @extra.skill_id, cap: 0 }] } }
    assert_equal 400, last_response.status
    assert_equal 5, definition.reload.student_claim_cap
    assert_equal 3, definition.student_skill_caps.sole.cap

    put_json url, { unit_definition: { student_claim_cap: nil, student_skill_caps: [] } }
    assert_equal 200, last_response.status, last_response_body
    assert_nil definition.reload.student_claim_cap
    assert_empty definition.student_skill_caps
  end

  def test_higher_claim_replaces_the_default_only_for_this_submission
    submit_claims
    get "#{@path}/submission_details"
    assert_equal @claims.pluck(:justification).sort, last_response_body.fetch('skill_claims').pluck('justification').sort
    assert_equal [@higher.id, @extra.id].sort, @task.skill_evidences.current.pluck(:skill_level_id).sort
    assert_equal @base, @definition.task_definition_skill_mappings.sole.skill_level

    upload_files('ready_for_feedback')
    assert_equal 201, last_response.status
    assert_equal @base, @task.skill_evidences.current.sole.skill_level
    assert_empty @task.skill_evidences.current.student_selected
  end

  def test_invalid_claims_leave_the_existing_submission_intact
    submit_claims
    ids = @task.skill_evidences.current.ids
    invalid = [
      [@claims.first.merge(justification: '  ')],
      [@claims.first.merge(skill_level_id: @base.id)],
      [@claims.first, @claims.first]
    ]
    invalid.each do |claims|
      assert_no_difference -> { @task.comments.count } do
        upload_files('ready_for_feedback', claims, comment: 'Please check the bridle adjustment.')
      end
      assert_equal 422, last_response.status
    end
    @extra.skill.update!(archived: true)
    upload_files('ready_for_feedback', @claims)
    assert_equal 422, last_response.status
    @framework.update!(archived: true)
    upload_files('ready_for_feedback', [@claims.first])
    assert_equal 422, last_response.status
    assert_equal ids.sort, @task.skill_evidences.current.ids.sort
  end

  def test_admin_without_a_unit_role_can_review_a_claim_and_move_to_discuss
    @definition.task_definition_skill_mappings.create!(skill: @extra.skill, skill_level: @extra)
    upload_files('ready_for_feedback', [@claims.first])
    assert_equal 201, last_response.status, last_response_body

    admin = FactoryBot.create(:user, :admin)
    assert_nil @task.unit.unit_role_for(admin)
    add_auth_header_for(user: admin)
    get "#{@path}/submission_details"
    assert last_response_body.fetch('can_review_skill_claims')
    claim_id = last_response_body.fetch('skill_claims').sole.fetch('id')

    put_json @review_path, { claim_ids: [claim_id] }
    assert_equal 200, last_response.status, last_response_body
    assert_equal TaskStatus.ready_for_feedback, @task.reload.task_status
    assert_equal admin.id, @task.skill_evidences.find(claim_id).verified_by_id
    assert_nil @task.skill_evidences.current.find_by!(skill_level: @extra).verified_by_id

    put_json @path, { trigger: 'discuss' }
    assert_equal 200, last_response.status, last_response_body
    assert_equal TaskStatus.discuss, @task.reload.task_status

    @task.add_text_comment(@tutor, 'The bridle adjustment kept the kite steady.')
    put_json @path, { trigger: 'complete' }
    assert_equal 200, last_response.status, last_response_body
    assert_equal TaskStatus.complete, @task.reload.task_status
    assert_equal 2, @task.skill_evidences.current.endorsed.count
  end

  def test_admin_cannot_verify_their_own_claims
    submit_claims
    @task.student.update!(role: Role.admin)
    add_auth_header_for(user: @task.student)

    put_json @review_path, { claim_ids: @task.skill_evidences.current.ids }
    assert_equal 403, last_response.status
    assert_includes last_response_body.fetch('error'), 'permission to verify'
    assert_equal TaskStatus.ready_for_feedback, @task.reload.task_status
    assert_equal 2, @task.skill_evidences.current.unverified.count
  end

  def test_only_an_assessor_can_confirm_the_entire_current_submission
    submit_claims
    old_ids = @task.skill_evidences.current.ids
    submit_claims
    ids = @task.skill_evidences.current.ids
    put_json @review_path, { claim_ids: ids }
    assert_equal 403, last_response.status

    add_auth_header_for(user: @tutor)
    %w[discuss complete].each do |trigger|
      put_json @path, { trigger: trigger }
      assert_equal 403, last_response.status
      assert_equal 'You must review the student-selected skills first.', last_response_body.fetch('error')
    end
    [old_ids, ids.take(1), ids + ids.take(1)].each do |selection|
      put_json @review_path, { claim_ids: selection }
      assert_equal 422, last_response.status
    end
    assert_equal TaskStatus.ready_for_feedback, @task.reload.task_status
    assert_equal ids.sort, @task.skill_evidences.current.unverified.ids.sort

    put_json @review_path, { claim_ids: ids.reverse }
    assert_equal 200, last_response.status
    assert last_response_body.fetch('verified_at')
    assert_equal TaskStatus.ready_for_feedback, @task.reload.task_status
    assert_empty @task.skill_evidences.current.endorsed
    verified = @task.skill_evidences.current.pluck(:verified_at)
    assert verified.all?
    assert_equal [@tutor.id], @task.skill_evidences.current.distinct.pluck(:verified_by_id)

    put_json @review_path, { claim_ids: ids }
    assert_equal 422, last_response.status

    put_json @path, { trigger: 'discuss' }
    assert_equal 200, last_response.status
    assert_equal TaskStatus.discuss, @task.reload.task_status
    @task.add_text_comment(@tutor, 'The wind measurements support your adjustments.')
    put_json @path, { trigger: 'complete' }
    assert_equal 200, last_response.status
    assert_equal ids.sort, @task.skill_evidences.endorsed.ids.sort
    assert_equal verified, @task.skill_evidences.current.pluck(:verified_at)
  end

  def test_sign_off_persists_if_completion_is_blocked_by_missing_feedback
    submit_claims
    add_auth_header_for(user: @tutor)
    put_json @review_path, { claim_ids: @task.skill_evidences.current.ids }
    assert_equal 200, last_response.status
    put_json @path, { trigger: 'complete' }
    assert_equal 403, last_response.status
    assert_equal TaskStatus.ready_for_feedback, @task.reload.task_status
    assert_empty @task.skill_evidences.current.unverified
    assert_empty @task.skill_evidences.current.endorsed
    @task.add_text_comment(@tutor, 'The wind measurements support your adjustments.')
    put_json @path, { trigger: 'complete' }
    assert_equal 200, last_response.status
    assert_equal 2, @task.skill_evidences.current.endorsed.count
    assert_empty @task.skill_evidences.current.unverified
  end

  def test_fix_requires_feedback_on_the_current_attempt_and_allows_new_claims_without_sign_off
    @task.add_text_comment(@tutor, 'Earlier feedback.').update!(created_at: 1.minute.ago)
    submit_claims
    ids = @task.skill_evidences.current.ids
    add_auth_header_for(user: @tutor)
    put_json @path, { trigger: 'fix_and_resubmit' }
    assert_equal 403, last_response.status
    assert_equal TaskStatus.ready_for_feedback, @task.reload.task_status

    @task.add_text_comment(@tutor, 'Include the wind measurements for each flight or remove that claim.')
    put_json @path, { trigger: 'fix_and_resubmit' }
    assert_equal 200, last_response.status, last_response_body
    assert_equal TaskStatus.fix_and_resubmit, @task.reload.task_status
    assert_equal ids.sort, @task.skill_evidences.current.unverified.ids.sort
    put_json @review_path, { claim_ids: ids }
    assert_equal 422, last_response.status

    add_auth_header_for(user: @task.student)
    upload_files('ready_for_feedback', [@claims.first])
    assert_equal 201, last_response.status, last_response_body
    claim = @task.skill_evidences.current.unverified.sole
    assert_equal @higher.id, claim.skill_level_id
    assert_not_includes ids, claim.id
  end

  def test_unchanged_claims_keep_the_original_review_on_a_new_feedback_submission
    submit_claims
    sign_off_claims
    previous = @task.skill_evidences.current.to_a

    get "#{@path}/skill_claim_options"
    assert last_response_body.fetch('feedback_available')
    prefilled = last_response_body.fetch('previous_claims')
    assert_equal(@claims.to_set(&:stringify_keys), prefilled.to_set { |row| row.except('verified_at') })
    assert prefilled.pluck('verified_at').all?

    submit_claims
    assert_equal TaskStatus.ready_for_feedback, @task.reload.task_status
    assert_empty @task.skill_evidences.current.unverified
    assert_empty @task.skill_evidences.current.endorsed
    previous.each do |old|
      assert old.reload.superseded_at
      assert_equal @tutor.id, old.verified_by_id
      replacement = @task.skill_evidences.current.find_by!(skill_level_id: old.skill_level_id)
      assert_not_equal old.submission_key, replacement.submission_key
      assert_equal old.verified_at, replacement.verified_at
      assert_equal old.verified_by_id, replacement.verified_by_id
    end

    add_auth_header_for(user: @tutor)
    put_json @review_path, { claim_ids: previous.map(&:id) }
    assert_equal 422, last_response.status
    put_json @path, { trigger: 'discuss' }
    assert_equal 200, last_response.status, last_response_body
  end

  def test_only_changed_levels_and_new_claims_require_review
    upload_files('ready_for_feedback', [@claims.first])
    sign_off_claims
    submit_claims
    assert_equal @extra, @task.skill_evidences.current.unverified.sole.skill_level
    sign_off_claims
    assert_empty @task.skill_evidences.current.unverified

    higher = @higher.skill.skill_levels.create!(rank: 4, name: 'Soar')
    changed = [@claims.first.merge(skill_level_id: higher.id), @claims.last]
    upload_files('ready_for_feedback', changed)
    assert_equal 201, last_response.status, last_response_body
    assert_equal higher, @task.skill_evidences.current.unverified.sole.skill_level
    assert_equal @tutor.id, @task.skill_evidences.current.find_by!(skill_level: @extra).verified_by_id
  end

  def test_removing_then_readding_a_claim_requires_a_new_review
    submit_claims
    sign_off_claims
    upload_files('ready_for_feedback', [@claims.last])
    assert_equal 201, last_response.status, last_response_body
    submit_claims
    assert_equal @higher, @task.skill_evidences.current.unverified.sole.skill_level
  end

  def test_status_change_and_invalid_resubmission_preserve_the_review
    submit_claims
    sign_off_claims
    ids = @task.skill_evidences.current.ids.sort
    put_json @path, { trigger: 'not_started' }
    assert_equal 200, last_response.status, last_response_body
    assert_equal TaskStatus.not_started, @task.reload.task_status
    upload_files('ready_for_feedback', [@claims.first.merge(justification: ' ')])
    assert_equal 422, last_response.status
    assert_equal ids, @task.skill_evidences.current.ids.sort
    assert_empty @task.skill_evidences.current.unverified

    upload_files('ready_for_feedback')
    assert_equal 201, last_response.status, last_response_body
    assert_equal @base, @task.skill_evidences.current.sole.skill_level
    get "#{@path}/skill_claim_options"
    assert_empty last_response_body.fetch('previous_claims')
  end

  def test_tutor_returning_a_no_file_task_to_feedback_preserves_signed_claims
    submit_claims
    sign_off_claims
    add_auth_header_for(user: @tutor)
    put_json @path, { trigger: 'discuss' }
    assert_equal 200, last_response.status, last_response_body
    assert_equal TaskStatus.discuss, @task.reload.task_status
    @definition.update!(allow_student_skill_selection: false, upload_requirements: [])
    submitted_at = @task.submission_date
    signed = @task.skill_evidences.current.order(:id).pluck(:id, :verified_by_id, :verified_at)

    assert_no_difference ['TaskSubmission.count', 'SkillEvidence.count'] do
      put_json @path, { trigger: 'ready_for_feedback' }
      assert_equal 200, last_response.status, last_response_body
    end

    assert_equal TaskStatus.ready_for_feedback, @task.reload.task_status
    assert_equal submitted_at, @task.submission_date
    assert_equal signed, @task.skill_evidences.current.order(:id).pluck(:id, :verified_by_id, :verified_at)
  end

  def test_tutor_requeuing_pending_claims_still_requires_review
    submit_claims
    pending = @task.skill_evidences.current.unverified.ids.sort
    @definition.update!(allow_student_skill_selection: false, upload_requirements: [])
    add_auth_header_for(user: @tutor)
    put_json @path, { trigger: 'working_on_it' }
    assert_equal 200, last_response.status, last_response_body
    put_json @path, { trigger: 'ready_for_feedback' }
    assert_equal 200, last_response.status, last_response_body
    assert_equal TaskStatus.ready_for_feedback, @task.reload.task_status
    assert_equal pending, @task.skill_evidences.current.unverified.ids.sort

    put_json @path, { trigger: 'discuss' }
    assert_equal 403, last_response.status
  end

  def test_resubmitting_from_discuss_requires_review_of_only_the_edited_explanation
    submit_claims
    sign_off_claims
    add_auth_header_for(user: @tutor)
    put_json @path, { trigger: 'discuss' }
    assert_equal 200, last_response.status, last_response_body
    assert_equal TaskStatus.discuss, @task.reload.task_status

    add_auth_header_for(user: @task.student)
    revised = [@claims.first.merge(justification: 'I tuned the bridle again.', verified_by_id: @tutor.id), @claims.last]
    upload_files('ready_for_feedback', revised)
    assert_equal 201, last_response.status, last_response_body
    add_auth_header_for(user: @tutor)
    get "#{@path}/submission_details"
    assert_equal 'ready_for_feedback', last_response_body.fetch('task_status')
    assert last_response_body.fetch('can_review_skill_claims')
    claims = last_response_body.fetch('skill_claims').index_by { |claim| claim['skill_level_id'] }
    assert claims.fetch(@extra.id).fetch('verified_at')
    assert_nil claims.fetch(@higher.id).fetch('verified_at')
    put_json @path, { trigger: 'discuss' }
    assert_equal 403, last_response.status
    put_json @review_path, { claim_ids: [claims.fetch(@higher.id).fetch('id')] }
    assert_equal 200, last_response.status, last_response_body
    assert_empty @task.skill_evidences.current.unverified
  end

  def test_requesting_feedback_on_completed_work_keeps_the_previous_endorsement_in_history
    complete_file_submission
    previous = @task.skill_evidences.current.endorsed.to_a
    assert_equal 2, previous.size

    revised = [@claims.last.merge(justification: 'I recorded the wind speed on each flight.')]
    upload_files('ready_for_feedback', revised)
    assert_equal 201, last_response.status, last_response_body
    assert_equal TaskStatus.ready_for_feedback, @task.reload.task_status
    assert_empty @task.skill_evidences.current.endorsed
    assert_equal revised.first[:justification], @task.skill_evidences.current.unverified.sole.justification
    assert_equal [@base.id, @extra.id].sort, @task.skill_evidences.current.pluck(:skill_level_id).sort
    previous.each do |row|
      assert row.reload.superseded_at
      assert row.endorsed_at
    end
    get "#{@path}/skill_claim_options"
    assert_equal revised.first.stringify_keys.merge('verified_at' => nil), last_response_body.fetch('previous_claims').sole
  end

  def test_replacing_files_cannot_change_claims_or_reopen_the_task
    complete_file_submission
    submitted_at = @task.reload.submission_date
    signed = @task.skill_evidences.current.endorsed.ids.sort
    assert_equal 2, signed.size
    assert_no_difference ['TaskSubmission.count', 'SkillEvidence.count'] do
      %w[reupload_evidence assess_in_portfolio need_help].each do |trigger|
        upload_files(trigger, [@claims.first])
        assert_equal 422, last_response.status, last_response_body
      end
      upload_files('reupload_evidence')
      assert_equal 201, last_response.status, last_response_body
    end
    assert_equal TaskStatus.complete, @task.reload.task_status
    assert_equal submitted_at, @task.submission_date
    assert_equal signed, @task.skill_evidences.current.endorsed.ids.sort
    assert_empty @task.skill_evidences.current.unverified
  end

  def test_portfolio_submission_without_files_preserves_signed_claims
    submit_claims
    sign_off_claims
    @definition.update!(assess_in_portfolio_only: true, allow_student_skill_selection: false, upload_requirements: [])
    signed = @task.skill_evidences.current.ids.sort
    put_json @path, { trigger: 'assess_in_portfolio', skill_claims: [@claims.first] }
    assert_equal 422, last_response.status
    put_json @path, { trigger: 'assess_in_portfolio' }
    assert_equal 200, last_response.status, last_response_body
    assert_equal TaskStatus.assess_in_portfolio, @task.reload.task_status
    assert_equal signed, @task.skill_evidences.current.ids.sort
    assert_empty @task.skill_evidences.current.unverified
  end

  def test_late_work_keeps_previous_claims_and_follows_the_unit_deadline_policy
    submit_claims
    sign_off_claims
    signed = @task.skill_evidences.current.ids.sort
    @definition.update!(start_date: 3.weeks.ago, target_date: 2.weeks.ago, due_date: 1.week.ago)
    [false, true].each do |portfolio|
      @task.unit.update!(mark_late_submissions_as_assess_in_portfolio: portfolio)
      put_json @path, { trigger: 'working_on_it' }
      get "#{@path}/skill_claim_options"
      assert_not last_response_body.fetch('feedback_available')
      upload_files('ready_for_feedback', [@claims.first])
      assert_equal 201, last_response.status, last_response_body
      expected = portfolio ? TaskStatus.assess_in_portfolio : TaskStatus.time_exceeded
      assert_equal expected, @task.reload.task_status
      assert_equal signed, @task.skill_evidences.current.ids.sort
      assert_empty @task.skill_evidences.current.unverified
    end
  end

  def test_overseer_awards_existing_sign_offs_and_leaves_only_new_claims_for_follow_up
    upload_files('ready_for_feedback', [@claims.first])
    sign_off_claims
    submit_claims
    pending = @task.skill_evidences.current.unverified.sole
    assert_equal @extra, pending.skill_level

    @task.apply_overseer_status!(TaskStatus.complete)
    assert @task.complete?
    assert_equal @higher, @task.skill_evidences.current.endorsed.sole.skill_level
    assert_nil pending.reload.verified_at
    assert_nil pending.endorsed_at

    sign_off_claims([pending.id])
    assert_equal [@higher.id, @extra.id].sort, @task.skill_evidences.current.endorsed.pluck(:skill_level_id).sort
    assert @task.reload.complete?
  end

  def test_overseer_only_bypasses_skill_review_for_its_own_status_change
    submit_claims
    @task.apply_overseer_status!(TaskStatus.discuss)
    assert_equal TaskStatus.discuss, @task.task_status
    assert_not @task.update(task_status: TaskStatus.complete)
    assert_includes @task.errors[:base], 'You must review the student-selected skills first.'

    @definition.update!(requires_discussion: true)
    @task.reload
    assert_raises(ActiveRecord::RecordInvalid) { @task.apply_overseer_status!(TaskStatus.complete) }
    assert_includes @task.errors[:task_status], "cannot be 'complete' until task has been discussed in class"
    assert_equal TaskStatus.discuss, @task.reload.task_status
    assert_not @task.update(task_status: TaskStatus.complete)
    assert_includes @task.errors[:base], 'You must review the student-selected skills first.'
    assert_empty @task.skill_evidences.current.endorsed
  end

  def test_batch_feedback_preserves_pending_claims_and_awards_only_the_submitted_base
    submit_claims
    pending = @task.skill_evidences.current.unverified.ids.sort
    @definition.task_definition_skill_mappings.destroy_all

    assert_empty batch_feedback('Discuss')
    assert_equal TaskStatus.discuss, @task.reload.task_status
    assert_empty @task.skill_evidences.current.endorsed
    assert_empty batch_feedback('Complete')
    assert_equal TaskStatus.complete, @task.reload.task_status
    assert_equal @base, @task.skill_evidences.current.endorsed.sole.skill_level
    assert_equal pending, @task.skill_evidences.current.unverified.ids.sort

    add_auth_header_for(user: @tutor)
    put_json @review_path, { claim_ids: pending.take(1) }
    assert_equal 422, last_response.status
    put_json @review_path, { claim_ids: pending }
    assert_equal 200, last_response.status, last_response_body
    assert_equal TaskStatus.complete, @task.reload.task_status
    assert_equal pending, @task.skill_evidences.current.endorsed.ids.sort
    assert_empty @task.skill_evidences.current.unverified
  end

  def test_batch_completion_only_awards_base_levels_even_after_sign_off
    submit_claims
    sign_off_claims
    signed = @task.skill_evidences.current.student_selected.order(:id).pluck(:id, :verified_at)
    assert_empty batch_feedback('Complete')
    assert_equal TaskStatus.complete, @task.reload.task_status
    assert_equal @base, @task.skill_evidences.current.endorsed.sole.skill_level
    assert_equal signed, @task.skill_evidences.current.student_selected.order(:id).pluck(:id, :verified_at)
    assert_empty @task.skill_evidences.current.student_selected.endorsed

    sign_off_claims(signed.map(&:first))
    assert_equal signed, @task.skill_evidences.current.endorsed.order(:id).pluck(:id, :verified_at)
  end

  def test_batch_completion_without_a_previous_submission_awards_base_skills
    assert_empty batch_feedback('Complete')
    assert_equal TaskStatus.complete, @task.reload.task_status
    assert_equal @base, @task.skill_evidences.current.endorsed.sole.skill_level
  end

  def test_batch_completion_recovers_only_unchanged_mappings_for_older_claims
    submit_claims
    @task.skill_evidences.find_by!(skill_level: @base).destroy!
    lower = @extra.skill.skill_levels.create!(rank: 1, name: 'Observe')
    @definition.task_definition_skill_mappings.create!(skill: lower.skill, skill_level: lower)

    assert_empty batch_feedback('Complete')
    assert_equal @base, @task.skill_evidences.current.endorsed.sole.skill_level
    assert_equal 2, @task.skill_evidences.current.unverified.count
  end

  def test_batch_feedback_reports_a_blocked_transition_without_applying_the_row
    submit_claims
    @definition.update!(requires_discussion: true)
    errors = batch_feedback('Complete')
    assert_match(/Unable to update task status/, errors.sole[:message])
    assert_equal TaskStatus.ready_for_feedback, @task.reload.task_status
    assert_empty @task.skill_evidences.current.endorsed
    assert_not @task.comments.exists?(comment: 'Imported kite feedback')
  end

  private

  def batch_feedback(status)
    unit = @task.unit
    csv = CSV.generate do |rows|
      rows << unit.check_mark_csv_headers.split(',')
      rows << [@task.student.username, @task.student.name, '', @definition.abbreviation, status, '', '0', 'Imported kite feedback']
    end
    success = []
    errors = []
    unit.update_task_status_from_csv(@tutor, csv, success, [], errors)
    if errors.empty?
      assert(success.any? { |result| result[:message].start_with?('Updated task') })
    else
      assert_empty success
    end
    errors
  end

  def complete_file_submission
    submit_claims
    sign_off_claims
    add_auth_header_for(user: @tutor)
    @task.add_text_comment(@tutor, 'The flight measurements match your model.')
    put_json @path, { trigger: 'complete' }
    assert_equal 200, last_response.status, last_response_body
    add_auth_header_for(user: @task.student)
  end

  def upload_files(trigger, claims = nil, comment: nil)
    header 'CONTENT_TYPE', nil
    params = { trigger: trigger }
    params[:skill_claims] = claims.to_json if claims
    params[:comment] = comment if comment
    post "#{@path}/submission", with_file('test_files/submissions/program.cs', 'application/json', params)
    # The fake Sidekiq worker leaves the upload queued, blocking the next submission.
    FileUtils.rm_rf(@task.student_work_dir(:new, false)) if last_response.status == 201
  end

  def sign_off_claims(claim_ids = @task.skill_evidences.current.unverified.ids)
    add_auth_header_for(user: @tutor)
    put_json @review_path, { claim_ids: claim_ids }
    assert_equal 200, last_response.status, last_response_body
    add_auth_header_for(user: @task.student)
  end

  def link_curriculum
    definition = UnitDefinition.create!(code: 'KITE101', name: 'Gliding practice', version: 'v1')
    @task.unit.update!(unit_definition: definition)
    definition
  end

  def submit_claims
    upload_files('ready_for_feedback', @claims)
    assert_equal 201, last_response.status, last_response_body
  end
end
