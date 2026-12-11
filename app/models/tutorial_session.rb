class TutorialSession < ApplicationRecord
  belongs_to :tutorial
  belongs_to :room, optional: true
  belongs_to :room_layout, optional: true

  has_many :tutorial_session_participants, dependent: :destroy
  has_many :tutorial_session_tables, dependent: :destroy
  has_many :tutorial_queue_entries, dependent: :destroy

  validates :week_start_on, :opened_at, presence: true
  validate :layout_belongs_to_room
  after_create :copy_room_tables

  def self.start!(tutorial:, week_start_on:)
    create_or_find_by!(tutorial: tutorial, week_start_on: week_start_on) do |session|
      session.room = tutorial.room
      session.room_layout = session.room&.active_room_layout
      session.opened_at = Time.current
    end
  end

  private

  def layout_belongs_to_room
    return if room_layout.nil? || room_layout.room == room

    errors.add(:room_layout, 'must belong to the session room')
  end

  def copy_room_tables
    room_layout&.room_tables&.each do |table|
      tutorial_session_tables.create!(room_table: table, label: table.label, x: table.x, y: table.y)
    end
  end
end
