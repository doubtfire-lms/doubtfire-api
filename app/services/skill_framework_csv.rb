# frozen_string_literal: true

# Each description appears once. The framework version, skill code and level rank
# identify records across installations without exposing database IDs in the file.
class SkillFrameworkCsv < CurriculumCsv
  HEADERS = %w[row_type framework_code framework_version skill_code rank name description official archived].freeze
  TYPES = %w[framework skill level].freeze

  def initialize(framework)
    super()
    @framework = framework
  end

  private

  def export_rows
    version = [@framework.code, @framework.version]
    yield ['framework', *version, nil, nil, @framework.name, @framework.description, nil, @framework.archived]
    @framework.skills.includes(:skill_levels).order(:code).each do |skill|
      yield ['skill', *version, skill.code, nil, skill.name, skill.description, nil, skill.archived]
      skill.skill_levels.sort_by(&:rank).each do |level|
        yield ['level', *version, skill.code, level.rank, level.name, level.description, level.official, nil]
      end
    end
  end

  def prepare_import(_rows)
    @framework.lock!
    @skills = @framework.skills.includes(:skill_levels).index_by { |skill| skill.code.downcase }
  end

  def record_for(row)
    unless row['framework_code'] == @framework.code && row['framework_version'] == @framework.version
      raise InvalidRow, "Expected framework #{@framework.code} #{@framework.version}."
    end

    record = find_record(row)
    field = record.is_a?(SkillLevel) ? 'official' : 'archived'
    record[field] = boolean(row[field], field) if row[field].present?
    update_details(record, row)
  end

  def find_record(row)
    type = row['row_type']
    code = row['skill_code'].to_s.strip
    key = code.downcase
    raise InvalidRow, 'Only skill and level rows can have a skill code.' if type == 'framework' && code.present?
    raise InvalidRow, 'A skill code is required.' if type != 'framework' && code.empty?
    raise InvalidRow, 'Only levels can have a rank.' if type != 'level' && row['rank'].present?

    rank = number(row, 'rank') if type == 'level'
    unique_row!(row, key, rank)
    case type
    when 'framework'
      @framework
    when 'skill'
      @skills[key] ||= @framework.skills.build(code: code)
    when 'level'
      skill = @skills[key]
      raise InvalidRow, "Include a skill row for #{code}." unless skill&.persisted?

      skill.skill_levels.find { |level| level.rank == rank } || skill.skill_levels.build(rank: rank)
    end
  end

  def boolean(value, field)
    case value.strip.downcase
    when 'true', 'yes', '1' then true
    when 'false', 'no', '0' then false
    else raise InvalidRow, "Use true or false for #{field}."
    end
  end
end
