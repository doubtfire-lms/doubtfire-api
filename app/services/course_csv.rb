# frozen_string_literal: true

# Definitions are exported once, even when shared between courses. Placements
# reference those versions, never a teaching period, project or enrolment.
class CourseCsv < CurriculumCsv
  HEADERS = %w[row_type course_code course_version unit_code unit_version name description kind
               group_position min_units framework_code framework_version skill_code rank].freeze
  COURSE_KEY = %w[course_code course_version].freeze
  UNIT_KEY = %w[unit_code unit_version].freeze
  FRAMEWORK_KEY = %w[framework_code framework_version].freeze
  SKILL_KEY = (FRAMEWORK_KEY + %w[skill_code]).freeze
  ROW_KEYS = {
    'course' => COURSE_KEY,
    'unit' => UNIT_KEY,
    'framework' => COURSE_KEY + FRAMEWORK_KEY,
    'group' => COURSE_KEY + %w[group_position],
    'placement' => COURSE_KEY + UNIT_KEY,
    'course_skill' => COURSE_KEY + SKILL_KEY,
    'unit_skill' => UNIT_KEY + SKILL_KEY,
    'course_claim_cap' => COURSE_KEY + SKILL_KEY,
    'unit_claim_cap' => UNIT_KEY + SKILL_KEY
  }.freeze
  TYPES = ROW_KEYS.keys.freeze

  private

  def export_rows(&)
    courses = Course.includes(:skill_frameworks, :course_unit_groups,
                              student_skill_caps: { skill: :skill_framework },
                              course_unit_definitions: [:unit_definition, :course_unit_group],
                              course_skill_requirements: [:skill_level, { skill: :skill_framework }])
    courses.order(:code, :version).each do |course|
      owner = { course_code: course.code, course_version: course.version }
      yield fields('course', owner, name: course.name, description: course.description, kind: course.kind)
      course.skill_frameworks.each do |framework|
        yield fields('framework', owner, framework_code: framework.code, framework_version: framework.version)
      end
      course.course_unit_groups.each do |group|
        yield fields('group', owner, name: group.name, group_position: group.position, min_units: group.min_units)
      end
      course.course_unit_definitions.each do |placement|
        unit = placement.unit_definition
        yield fields('placement', owner, unit_code: unit.code, unit_version: unit.version,
                                         group_position: placement.course_unit_group&.position || 'core')
      end
      course.course_skill_requirements.each { |target| yield target_fields('course_skill', owner, target) }
      claim_cap_rows('course_claim_cap', owner, course, &)
    end

    units = UnitDefinition.includes(student_skill_caps: { skill: :skill_framework },
                                    unit_definition_skill_requirements: [:skill_level, { skill: :skill_framework }])
    units.order(:code, :version).each do |unit|
      owner = { unit_code: unit.code, unit_version: unit.version }
      yield fields('unit', owner, name: unit.name, description: unit.description)
      unit.unit_definition_skill_requirements.each { |target| yield target_fields('unit_skill', owner, target) }
      claim_cap_rows('unit_claim_cap', owner, unit, &)
    end
  end

  def fields(type, owner, attributes)
    values = owner.merge(attributes, row_type: type)
    HEADERS.map { |key| values[key.to_sym] }
  end

  def target_fields(type, owner, target)
    framework = target.skill.skill_framework
    fields(type, owner, framework_code: framework.code, framework_version: framework.version,
                        skill_code: target.skill.code, rank: target.skill_level.rank)
  end

  def claim_cap_rows(type, owner, curriculum)
    yield fields(type, owner, rank: curriculum.student_claim_cap) if curriculum.student_claim_cap
    curriculum.student_skill_caps.each do |entry|
      framework = entry.skill.skill_framework
      yield fields(type, owner, framework_code: framework.code, framework_version: framework.version,
                                skill_code: entry.skill.code, rank: entry.cap)
    end
  end

  def validate_import(rows)
    rows.each do |row|
      with_row_errors(row) do
        type = row['row_type']
        columns = ROW_KEYS[type]
        raise InvalidRow, "Unknown row type '#{type}'." unless columns

        key = row.values_at(*columns).map { |value| value&.rstrip&.downcase }
        if type.end_with?('_claim_cap')
          number(row, 'rank')
          if row.values_at(*SKILL_KEY).all?(&:blank?)
            key.pop(SKILL_KEY.length)
          elsif row.values_at(*SKILL_KEY).any?(&:blank?)
            raise InvalidRow, 'Supply the framework, version and skill code together for a skill-specific limit.'
          end
        end
        key[-1] = number(row, 'group_position', minimum: 0) if type == 'group'
        unique_row!(row, *key)
      end
    end
  end

  def prepare_import(rows)
    group_rows = rows.select do |row|
      row['row_type'] == 'group' ||
        (row['row_type'] == 'placement' && row['group_position'].present? && row['group_position'] != 'core')
    end
    course_keys = group_rows.map { |row| row.values_at(*COURSE_KEY) }.uniq
    # Group edits in the API use the same course lock.
    Course.where(%i[code version] => course_keys).order(:id).lock.load if course_keys.any?

    @courses = Course.includes(:course_frameworks, :course_unit_groups, :course_unit_definitions, :course_skill_requirements, :student_skill_caps)
                     .index_by { |record| [record.code, record.version] }
    @units = UnitDefinition.includes(:unit_definition_skill_requirements, :student_skill_caps).index_by { |record| [record.code, record.version] }
    @frameworks = SkillFramework.includes(skills: :skill_levels).index_by { |record| [record.code, record.version] }

    group_rows.each do |row|
      with_row_errors(row) do
        position = number(row, 'group_position', minimum: 0)
        course = @courses[row.values_at(*COURSE_KEY)]
        existing_group(course, position) if course
      end
    end
  end

  def record_for(row)
    case row['row_type']
    when 'course', 'unit'
      definition_for(row)
    when 'framework'
      course = lookup(@courses, row, 'course')
      framework = lookup(@frameworks, row, 'framework')
      course.course_frameworks.detect { |link| link.skill_framework_id == framework.id } ||
        course.course_frameworks.build(skill_framework: framework)
    when 'group'
      group_for(row)
    when 'placement'
      placement_for(row)
    when 'course_skill', 'unit_skill'
      target_for(row)
    when 'course_claim_cap', 'unit_claim_cap'
      claim_cap_for(row)
    end
  end

  def lookup(records, row, type)
    key = row.values_at("#{type}_code", "#{type}_version")
    record = records[key]
    raise InvalidRow, "Unknown #{type} version #{key.join(' ')}." unless record&.persisted?

    record
  end

  def definition_for(row)
    type = row['row_type']
    code, version = row.values_at("#{type}_code", "#{type}_version")
    if type == 'course'
      record = @courses[[code, version]] ||= Course.new(code: code, version: version)
      record.kind = row['kind'] if row['kind'].present?
    else
      record = @units[[code, version]] ||= UnitDefinition.new(code: code, version: version)
    end
    update_details(record, row)
    # Check existing unit names even when the CSV repeats the saved values.
    record.validate! if type == 'unit' && !record.changed?
    record
  end

  def group_for(row)
    course = lookup(@courses, row, 'course')
    position = number(row, 'group_position', minimum: 0)
    group = existing_group(course, position) || course.course_unit_groups.build(position: position)
    group.name = row['name'] if row['name'].present?
    group.min_units = number(row, 'min_units') if row['min_units'].present?
    group
  end

  def existing_group(course, position)
    matches = course.course_unit_groups.select { |entry| entry.position == position }
    raise InvalidRow, "Multiple groups have position #{position} in #{course.code}." if matches.many?

    matches.first
  end

  def placement_for(row)
    course = lookup(@courses, row, 'course')
    unit = lookup(@units, row, 'unit')
    placement = course.course_unit_definitions.detect { |item| item.unit_definition_id == unit.id } ||
                course.course_unit_definitions.build(unit_definition: unit)
    if row['group_position'] == 'core'
      placement.course_unit_group = nil
    elsif row['group_position'].present?
      position = number(row, 'group_position', minimum: 0)
      group = existing_group(course, position)
      raise InvalidRow, "Missing group #{position} for #{course.code}." unless group&.persisted?

      placement.course_unit_group = group
    end
    placement
  end

  def claim_cap_for(row)
    owner = row['row_type'] == 'course_claim_cap' ? lookup(@courses, row, 'course') : lookup(@units, row, 'unit')
    cap = number(row, 'rank')
    if row['skill_code'].blank?
      owner.student_claim_cap = cap
      return owner
    end

    framework = lookup(@frameworks, row, 'framework')
    skill = framework.skills.detect { |item| item.code == row['skill_code'] }
    raise InvalidRow, "Unknown skill #{row['skill_code']} in #{framework.code}." unless skill

    entry = owner.student_skill_caps.detect { |item| item.skill_id == skill.id } || owner.student_skill_caps.build(skill: skill)
    entry.cap = cap
    entry
  end

  def target_for(row)
    framework = lookup(@frameworks, row, 'framework')
    skill = framework.skills.detect { |item| item.code == row['skill_code'] }
    rank = number(row, 'rank')
    level = skill&.skill_levels&.detect { |item| item.rank == rank }
    raise InvalidRow, "Import #{row['skill_code']} level #{rank} into #{framework.code} first." unless level

    if row['row_type'] == 'course_skill'
      owner = lookup(@courses, row, 'course')
      requirements = owner.course_skill_requirements
    else
      owner = lookup(@units, row, 'unit')
      requirements = owner.unit_definition_skill_requirements
    end
    requirement = requirements.detect { |item| item.skill_id == skill.id } || requirements.build(skill: skill)
    requirement.skill_level = level
    requirement
  end
end
