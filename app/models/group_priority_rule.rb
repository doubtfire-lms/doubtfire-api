#
# A staff preference for which students a group should get first.
#
#   student      - this particular student
#   unit_result  - students who have a project in another unit, optionally with
#                  at least minimum_grade (0 P, 1 C, 2 D, 3 HD)
#
# Course and major rules can be added as kind 2 once that data is in OnTrack.
#
class GroupPriorityRule < ApplicationRecord
  WEIGHTS = { 'low' => 1, 'medium' => 2, 'high' => 4 }.freeze

  belongs_to :group
  belongs_to :project, optional: true
  belongs_to :required_unit, class_name: 'Unit', optional: true

  enum :kind, { student: 0, unit_result: 1 }
  enum :strength, { low: 0, medium: 1, high: 2 }

  validates :project, presence: true, if: :student?
  validates :required_unit, presence: true, if: :unit_result?
  validates :minimum_grade, inclusion: { in: GradeHelper::RANGE }, allow_nil: true
  validate :project_must_be_in_unit, if: :student?

  def weight
    WEIGHTS.fetch(strength)
  end

  # results comes from GroupPriorityRule.results_lookup
  def matches?(project, results)
    case kind
    when 'student'
      project_id == project.id
    when 'unit_result'
      key = [required_unit_id, project.user_id]
      results.key?(key) && (minimum_grade.nil? || results[key].to_i >= minimum_grade)
    else
      false
    end
  end

  # Loads the grades every unit_result rule needs in one query:
  # { [unit_id, user_id] => grade }
  def self.results_lookup(rules, projects)
    unit_ids = rules.select(&:unit_result?).map(&:required_unit_id).uniq
    return {} if unit_ids.empty?

    Project.where(unit_id: unit_ids, user_id: projects.map(&:user_id))
           .pluck(:unit_id, :user_id, :grade)
           .to_h { |unit_id, user_id, grade| [[unit_id, user_id], grade] }
  end

  private

  def project_must_be_in_unit
    return if project.nil? || group.nil? || project.unit_id == group.group_set.unit_id

    errors.add(:project, "must be in the group's unit")
  end
end
