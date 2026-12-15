class Campus < ApplicationRecord
  # Relationships
  has_many :buildings, dependent: :restrict_with_exception
  has_many :building_floors, through: :buildings
  has_many :rooms, through: :building_floors
  has_many :tutorials, dependent: :restrict_with_exception
  has_many :projects, dependent: :restrict_with_exception

  # Callbacks - methods called are private
  before_destroy :can_destroy?

  # Always add a unique index with uniqueness constraint
  # This is to prevent new records from passing the validations when checked at the same time before being written
  validates :name,         presence: true, uniqueness: true
  validates :mode,         presence: true
  validates :abbreviation, presence: true, uniqueness: true

  validates :active, inclusion: { :in => [true, false] }

  validate :valid_timezone

  after_destroy :invalidate_cache
  after_save :invalidate_cache

  enum :mode, { timetable: 0, automatic: 1, manual: 2 }

  def self.find(id)
    Rails.cache.fetch("campuses/#{id}", expires_in: 12.hours) do
      super
    end
  end

  def self.find_by(*args)
    key = args.map { |arg|
      if arg.instance_of? Hash
        arg.map { |k, v| "#{k}=#{v}" }.join('/')
      else
        arg
      end
    }.join('/')

    Rails.cache.fetch("campuses/#{key}", expires_in: 12.hours, skip_nil: true) do
      super
    end
  end

  def timezone
    super || Time.zone.name
  end

  private

  def invalidate_cache
    Rails.cache.delete("campuses/#{id}")
    Rails.cache.delete("campuses/name=#{name}")
    Rails.cache.delete("campuses/abbreviation=#{abbreviation}")
    # CSV imports use a combined lookup for either value.
    [name, abbreviation].each do |value|
      Rails.cache.delete("campuses/abbreviation = :name OR name = :name/name=#{value}")
    end
  end

  def can_destroy?
    return true if projects.count == 0 and tutorials.count == 0

    errors.add :base, "Cannot delete campus with projects and tutorials"
    throw :abort
  end

  def valid_timezone
    return if timezone.nil?

    tz = timezone.strip
    if tz.empty? || !ActiveSupport::TimeZone[tz]
      errors.add(:timezone, "'#{timezone}' is not a valid timezone")
    end
  end
end
