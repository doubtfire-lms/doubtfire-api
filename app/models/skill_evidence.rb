class SkillEvidence < ApplicationRecord
  belongs_to :task
  belongs_to :skill_level
  belongs_to :verified_by, class_name: 'User', optional: true

  validates :submission_key, :submitted_at, presence: true
  validates :skill_level_id, uniqueness: { scope: [:task_id, :submission_key] }

  scope :current, -> { where(superseded_at: nil, archived_at: nil) }
  scope :endorsed, -> { where.not(endorsed_at: nil) }
  scope :student_selected, -> { where.not(justification: nil) }
  scope :unverified, -> { student_selected.where(verified_by_id: nil).or(student_selected.where(verified_at: nil)) }

  class InvalidClaim < StandardError; end
  class ReviewNotPermitted < StandardError; end

  # Sign-off belongs to the claim. Endorsement belongs to the completed submission.
  def retain_verification_from(previous)
    return unless previous&.verified_by_id && previous.verified_at
    return unless previous.skill_level_id == skill_level_id && previous.justification == justification

    self.verified_by_id = previous.verified_by_id
    self.verified_at = previous.verified_at
  end

  # A higher claim replaces the staff level for this submission only.
  def self.student_claims(rows, mappings, project)
    unless rows.is_a?(Array) && rows.all? { |row| row.is_a?(Hash) && row['skill_level_id'].is_a?(Integer) }
      raise InvalidClaim, 'Supply a list of skill claims.'
    end

    limits = SkillClaimLimits.new(project)
    levels = SkillLevel.includes(skill: :skill_framework).where(id: rows.pluck('skill_level_id')).index_by(&:id)
    rows.each_with_object({}) do |row, claims|
      level = levels[row['skill_level_id']]
      skill = level&.skill
      if !skill || skill.archived? || skill.skill_framework.archived?
        raise InvalidClaim, 'Select an existing level from an active skill and framework.'
      end

      justification = row['justification']
      unless justification.is_a?(String) && justification.present? && justification.length <= 4000
        raise InvalidClaim, 'Explain each skill and level in 1 to 4000 characters.'
      end
      raise InvalidClaim, 'Choose one level per skill.' if claims.key?(skill.id)

      mapped_level = mappings[skill.id]
      if mapped_level && level.rank <= mapped_level.rank
        raise InvalidClaim, "Choose a level above the task's level for #{skill.code}."
      end
      cap = limits.cap_for(skill.id)
      if cap && level.rank >= cap
        raise InvalidClaim, "Choose a level below #{cap} for #{skill.code} or remove the claim."
      end
      claims[skill.id] = { skill_level: level, justification: justification.strip }
    end
  end
end
