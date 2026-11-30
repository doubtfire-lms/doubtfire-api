class RoomLayout < ApplicationRecord
  belongs_to :room
  belongs_to :unit
  belongs_to :created_by, class_name: 'User'
  has_many :room_tables, -> { order(:id) }, dependent: :destroy

  validates :name, presence: true, length: { maximum: 255 }
  validates :floor_plan_key, format: { with: /\A[0-9a-f-]+\.(png|jpg)\z/ }

  after_destroy_commit :remove_unused_floor_plan

  def self.create_with_plan!(room:, unit:, created_by:, name:, image:, extension:, tables:)
    transaction do |tx|
      layout = create!(room: room, unit: unit, created_by: created_by, name: name,
                       floor_plan_key: "#{SecureRandom.uuid}.#{extension}")
      tables.each { |attributes| layout.room_tables.create!(attributes) }
      path = layout.floor_plan_path
      tx.after_rollback { FileUtils.rm_f(path) }
      FileUtils.mkdir_p(File.dirname(path))
      FileUtils.copy_file(image.path, path)
      layout
    end
  end

  def floor_plan_path
    File.join(Doubtfire::Application.config.student_work_dir, 'room_layouts', floor_plan_key)
  end

  def next_table_label
    labels = room_tables.pluck(:label).to_set
    number = 1
    number += 1 while labels.include?(number.to_s)
    number.to_s
  end

  private

  def remove_unused_floor_plan
    FileUtils.rm_f(floor_plan_path) unless RoomLayout.exists?(floor_plan_key: floor_plan_key)
  end
end
