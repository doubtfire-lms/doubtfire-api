class SkillLevel < ApplicationRecord
  belongs_to :skill
  has_many :skill_evidences, dependent: :restrict_with_exception

  validates :name, :rank, presence: true
  validates :rank, uniqueness: { scope: :skill_id }, numericality: { only_integer: true, greater_than: 0 }
  validate :rank_cannot_change, if: -> { persisted? && will_save_change_to_rank? }

  private

  def rank_cannot_change
    errors.add(:rank, 'cannot change after a level is created')
  end
end
