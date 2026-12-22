require 'test_helper'

class GroupPriorityRuleTest < ActiveSupport::TestCase
  def setup
    @unit = FactoryBot.create(:unit, with_students: false)
    @campus = @unit.tutorials.first.campus
    @group = FactoryBot.create(:group, group_set: FactoryBot.create(:group_set, unit: @unit, allocation_type: :preferential))
    @student = FactoryBot.create(:user, :student)
    @project = @unit.enrol_student(@student, @campus)
  end

  def test_student_rules_need_a_student_from_the_same_unit
    assert rule(kind: :student, project: @project).valid?
    assert_not rule(kind: :student).valid?
    assert_not rule(kind: :student, project: FactoryBot.create(:project)).valid?
  end

  def test_student_rules_match_only_that_student
    other = @unit.enrol_student(FactoryBot.create(:user, :student), @campus)
    student_rule = rule(kind: :student, project: @project)

    assert student_rule.matches?(@project, {})
    assert_not student_rule.matches?(other, {})
  end

  def test_unit_result_rules_check_the_other_unit
    earlier_unit = FactoryBot.create(:unit, with_students: false)
    earlier_unit.enrol_student(@student, earlier_unit.tutorials.first.campus).update!(grade: 3)
    newcomer = @unit.enrol_student(FactoryBot.create(:user, :student), @campus)

    hd_rule = rule(kind: :unit_result, required_unit: earlier_unit, minimum_grade: 3)
    any_result_rule = rule(kind: :unit_result, required_unit: earlier_unit)
    results = GroupPriorityRule.results_lookup([hd_rule, any_result_rule], [@project, newcomer])

    assert hd_rule.matches?(@project, results)
    assert any_result_rule.matches?(@project, results)
    assert_not hd_rule.matches?(newcomer, results)
    assert_not any_result_rule.matches?(newcomer, results)
  end

  def test_strength_sets_the_weight
    weights = %i[low medium high].map { |strength| rule(kind: :student, project: @project, strength: strength).weight }

    assert_equal [1, 2, 4], weights
  end

  private

  def rule(**attributes)
    GroupPriorityRule.new({ group: @group, strength: :medium }.merge(attributes))
  end
end
