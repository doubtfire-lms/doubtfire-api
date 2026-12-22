class ProgramSyncLink < ApplicationRecord
  TYPES = %w[UnitRole TutorialStream Tutorial GroupSet Group TaskDefinition UnitContentSite UnitContentLink
             TaskDefinitionGradeDueDate TaskDefinitionSkillMapping DiscussionPrompt OverseerStep].freeze

  belongs_to :program, class_name: 'Unit'
  belongs_to :unit

  validates :record_type, inclusion: { in: TYPES }
  validates :source_id, :copy_id, presence: true

  def self.for_copy(record)
    find_by(record_type: record.class.name, copy_id: record.id) if record&.persisted?
  end

  def self.for_source(record)
    where(record_type: record.class.name, source_id: record.id)
  end

  def self.inherited_ids(unit)
    where(unit: unit).pluck(:record_type, :copy_id).group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
  end

  # The child role may be higher than the role guaranteed by the Program.
  def self.active_staff_roles(unit)
    UnitRole.joins(:role)
            .joins('INNER JOIN program_sync_links ON program_sync_links.source_id = unit_roles.id')
            .where(program_sync_links: { unit_id: unit.id, record_type: 'UnitRole' }, observer_only: [false, nil])
            .pluck('program_sync_links.copy_id', 'roles.name').to_h
  end

  def self.group_source_id(group)
    for_copy(group)&.source_id || group.id
  end
end
