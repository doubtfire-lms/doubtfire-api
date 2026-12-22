class ProgramGroupRule < ApplicationRecord
  # MariaDB exposes JSON columns as text to Active Record.
  attribute :group_keys, :json, default: -> { {} }

  belongs_to :group_set
  belongs_to :initial_group, class_name: 'Group', optional: true
  belongs_to :advance_from, class_name: 'Group', optional: true
  belongs_to :advance_to, class_name: 'Group', optional: true

  before_validation :assign_keys
  validate :valid_destinations

  def destination(previous, program)
    return initial_group unless previous
    return if previous.group_key.nil?

    id = group_keys.key(previous.group_key)
    return if id.nil?
    return advance_to if previous.program_id != program.id && advance_from_id == id.to_i

    group_set.groups.find_by(id: id)
  end

  # Reuse the stable keys even if the offering's groups were renamed.
  def rollover!(new_set, groups)
    keys = group_keys.filter_map do |id, key|
      copy = groups[id.to_i]
      [copy.id.to_s, key] if copy
    end.to_h
    self.class.create!(group_set: new_set, set_key: set_key, group_keys: keys,
                       initial_group: groups[initial_group_id], advance_from: groups[advance_from_id],
                       advance_to: groups[advance_to_id])
  end

  private

  def assign_keys
    self.set_key ||= SecureRandom.uuid
    keys = (group_keys || {}).dup
    Group.where(group_set: group_set).ids.each { |id| keys[id.to_s] ||= SecureRandom.uuid }
    self.group_keys = keys
  end

  def valid_destinations
    errors.add(:group_set, 'must belong to a Program') unless group_set.unit.program_definition_id?
    if advance_from_id.present? != advance_to_id.present?
      errors.add(:base, 'Select both groups for progression or leave both empty.')
    end
    [initial_group, advance_from, advance_to].compact.each do |group|
      errors.add(:base, 'Choose groups from the selected set.') unless group.group_set_id == group_set_id
    end
  end
end
