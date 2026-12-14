# A cap is the first excluded rank. A skill-specific cap can tighten a
# curriculum-wide cap, and neither changes the levels assigned by staff.
class SkillClaimLimits
  def initialize(project)
    @skill_caps = {}
    definition = project.unit.unit_definition
    return unless definition

    curricula = [definition, *applicable_courses(definition, project.user_id)]
    @default_cap = curricula.filter_map(&:student_claim_cap).min
    curricula.each do |curriculum|
      curriculum.student_skill_caps.each do |entry|
        @skill_caps[entry.skill_id] = [cap_for(entry.skill_id), entry.cap].compact.min
      end
    end
  end

  def cap_for(skill_id)
    @skill_caps.fetch(skill_id, @default_cap)
  end

  def allowed_level_ids(mappings)
    assigned = mappings.to_h { |mapping| [mapping.skill_id, mapping.skill_level.rank] }
    SkillLevel.joins(skill: :skill_framework)
              .where(skills: { archived: false }, skill_frameworks: { archived: false })
              .pluck(:id, :skill_id, :rank).filter_map do |id, skill_id, rank|
      cap = cap_for(skill_id)
      id if rank > assigned.fetch(skill_id, 0) && (!cap || rank < cap)
    end
  end

  private

  # Until enrolments are available, respect the limits of every course sharing this definition.
  def applicable_courses(definition, user_id)
    linked = definition.courses.preload(:student_skill_caps).to_a
    return linked if linked.size < 2

    enrolled_ids = CourseEnrolment.where(user_id: user_id, course_id: linked.map(&:id)).pluck(:course_id)
    return linked if enrolled_ids.empty?

    linked.select { |course| enrolled_ids.include?(course.id) }
  end
end
