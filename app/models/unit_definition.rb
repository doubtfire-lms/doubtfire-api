class UnitDefinition < ApplicationRecord
  has_many :units, dependent: :restrict_with_exception
  has_many :unit_definition_skill_requirements, dependent: :destroy
  has_many :student_skill_caps, as: :curriculum, dependent: :destroy
  has_many :course_unit_definitions, dependent: :destroy
  has_many :courses, through: :course_unit_definitions

  validates :code, :name, :version, presence: true
  validates :name, allowed_characters: { type: :unit_name }
  validates :version, uniqueness: { scope: :code }
  validates :student_claim_cap, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validate :linked_code_cannot_change, if: -> { will_save_change_to_code? && units.exists? }

  after_update :sync_linked_units, if: -> { saved_change_to_name? || saved_change_to_description? }

  private

  def linked_code_cannot_change
    errors.add(:code, 'cannot change while unit offerings are linked')
  end

  def sync_linked_units
    units.includes(:unit_definition).find_each(&:save!)
  end
end
