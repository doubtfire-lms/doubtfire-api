# frozen_string_literal: true

require 'test_helper'

class GrantStaffExtensionsJobTest < ActiveSupport::TestCase
  def test_reports_a_row_for_each_requested_project
    unit = FactoryBot.create(:unit, :single_student, task_count: 1)
    project = unit.projects.first
    staff = FactoryBot.create(:user, role: Role.tutor)
    unit.employ_staff(staff, Role.tutor)
    td = unit.task_definitions.first
    td.update!(target_date: Time.zone.now + 1.week, due_date: Time.zone.now + 2.weeks)

    at_deadline = unit.projects.create!(user: FactoryBot.create(:user, role: Role.student), enrolled: true)
    at_deadline.task_for_task_definition(td).update!(extensions: 1)
    withdrawn = unit.projects.create!(user: FactoryBot.create(:user, role: Role.student), enrolled: false)
    other_unit_project = FactoryBot.create(:project)

    project_ids = [project.id, at_deadline.id, withdrawn.id, other_unit_project.id, 999_999, project.id]
    result, progress = run_job(staff, unit, td, project_ids)

    ids = ->(key) { result[key].map { |r| r['row']['project_id'] } }
    assert_equal [project.id], ids.call('success'), 'Duplicate IDs should be granted once'
    assert_match(/\A1 week: /, result['success'][0]['message'])
    assert_equal project.student.username, result['success'][0]['row']['username']
    assert_equal [withdrawn.id], ids.call('ignored')
    assert_equal 'Student is no longer enrolled', result['ignored'][0]['message']
    assert_equal [at_deadline.id, other_unit_project.id, 999_999], ids.call('errors')
    assert_equal 'Project not found in this unit', result['errors'][1]['message']
    assert_equal [5, 5], progress.last, 'Progress should count each unique project'

    # A failed row does not undo the others, and leaves nothing behind
    assert_equal 1, project.task_for_task_definition(td).extensions
    at_deadline_task = at_deadline.task_for_task_definition(td)
    assert_equal 1, at_deadline_task.reload.extensions
    assert_empty ExtensionComment.where(task_id: at_deadline_task.id)
    assert_equal 0, withdrawn.task_for_task_definition(td).extensions
  end

  private

  def run_job(user, unit, task_definition, project_ids)
    job = GrantStaffExtensionsJob.new
    stored = {}
    progress = []
    count = nil
    job.define_singleton_method(:total) { |value| count = value }
    job.define_singleton_method(:at) { |value, *_| progress << [value, count] }
    job.define_singleton_method(:store) { |data| stored.merge!(data) }
    job.perform(user.id, unit.id, task_definition.id, project_ids, 1, 'Per project results')
    [JSON.parse(stored[:result]), progress]
  end
end
