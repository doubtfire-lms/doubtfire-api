require "test_helper"

class CampusTest < ActiveSupport::TestCase

  # FactoryBot.create will create campus from the values defined in the Campus factory
  # We can override the values as well, for specific test cases it is recommended that we do
  # FactoryBot.create(:campus, name: 'Burwood')
  def test_default_create
    campus = FactoryBot.create(:campus)
    assert campus.valid?
  end

  def test_specific_create
    campus = FactoryBot.create(:campus, name: 'Australia', abbreviation: 'Aus')
    assert_equal(campus.name, 'Australia')
    assert_equal campus.abbreviation, 'Aus'
    assert campus.valid?
  end

  def test_duplicate_campus_is_not_allowed
    campus = FactoryBot.create(:campus, name: 'Australia', abbreviation: 'Aus')
    campus = FactoryBot.build(:campus, name: 'Australia', abbreviation: 'Aus')
    assert campus.invalid?
  end

  def test_find_cached
    id = Campus.first.id
    Rails.cache.clear
    activity_type = Campus.find(id)
    assert Rails.cache.exist?("campuses/#{id}")
  end

  def test_find_by_name_cached
    name = Campus.first.name
    Rails.cache.clear
    activity_type = Campus.find_by(name: name)
    assert Rails.cache.exist?("campuses/name=#{name}")
  end

  def test_find_by_abbreviation_cached
    abbreviation = Campus.first.abbreviation
    Rails.cache.clear
    activity_type = Campus.find_by(abbreviation: abbreviation)
    assert Rails.cache.exist?("campuses/abbreviation=#{abbreviation}")
  end

  def test_creating_campus_clears_cached_import_misses
    query = 'abbreviation = :name OR name = :name'
    campus = FactoryBot.build(:campus, name: 'Wildflower Ridge', abbreviation: 'WFR')
    [campus.name, campus.abbreviation].each do |value|
      key = "campuses/#{query}/name=#{value}"
      assert_nil Campus.find_by(query, name: value)
      assert_not Rails.cache.exist?(key)
      Rails.cache.write(key, nil) # Simulate a miss cached by an older worker.
    end

    campus.save!

    assert_equal campus, Campus.find_by(query, name: campus.name)
    assert_equal campus, Campus.find_by(query, name: campus.abbreviation)
  end

  def test_valid_timezone
    campus = FactoryBot.create(:campus)
    campus.timezone = "Invalid timezone"
    assert_not campus.valid?, "Timezone should not be valid"

    campus.timezone = "melbourne"
    assert_not campus.valid?, "Timezone should not be valid due to case sensitivity"

    campus.timezone = "Melbourne"
    assert campus.valid?, "Timezone should be valid"

    campus.timezone = "Australia/Melbourne"
    assert campus.valid?, "Timezone should be valid"

    campus.timezone = "Asia/Kuala_Lumpur"
    assert campus.valid?, "Timezone should be valid"

    campus.timezone = nil
    assert campus.valid?, "Nil timezone should be valid"
    assert_equal Time.zone.name, campus.timezone, "Nil timezone should return default API timezone"

    campus.timezone = "   "
    assert_not campus.valid?, "Blank timezone should not be valid"
  end
end
