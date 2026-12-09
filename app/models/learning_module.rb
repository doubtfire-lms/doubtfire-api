class LearningModule < ApplicationRecord
  has_many :module_task_definitions, dependent: :restrict_with_error

  validates :name, presence: true, uniqueness: true
  validates :description, length: { maximum: 4095 }, allow_blank: true
end
