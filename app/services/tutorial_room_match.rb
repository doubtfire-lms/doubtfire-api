class TutorialRoomMatch
  def initialize(campus, location)
    @campus = campus
    @location = location.to_s.squish
  end

  def find
    return if @campus.nil? || @location.empty?

    timetable_code = malaysia_timetable_code
    codes = [@location, @location.split(/[[:space:]·_.]+/).last, timetable_code].compact.uniq
    rooms = @campus.rooms.where(active: true)
    candidates = rooms.where(room_code: codes).or(rooms.where(loc_code: @location)).preload(building_floor: :building)
    matches = candidates.select do |room|
      timetable_code&.casecmp?(room.room_code) || location_labels(room).any? { |label| @location.casecmp?(label.squish) }
    end
    matches.first if matches.one?
  end

  private

  def malaysia_timetable_code
    return unless @campus.abbreviation.casecmp?('MA')

    code = @location[/\AMA_.+_([^_]+)\z/i, 1]
    parts = /\A(\d+)-(\d+)-(\d{2})\z/.match(code || @location)
    parts ? "#{parts[1].to_i}#{parts[2].to_i}#{parts[3]}" : code
  end

  def location_labels(room)
    floor = room.building_floor
    building = floor.building
    building_label = [building.code, building.full_name].uniq.join(' · ')
    floor_labels = [floor.location_label, "Floor #{floor.code}"]
    floor_labels += floor_labels.map { |label| label.sub('Floor ', 'Level ') }
    room_codes = [room.room_code, room.display_code].uniq

    [room.loc_code, *room_codes].compact + room_codes.flat_map do |code|
      ["#{building.code}.#{floor.code}.#{code}"] +
        building_room_labels(building, code) +
        floor_labels.uniq.flat_map do |floor_label|
          ["#{building_label} · #{floor_label} · #{code}", "#{building.code} #{floor_label} #{code}"]
        end
    end
  end

  def building_room_labels(building, room_code)
    name = building.full_name.sub(/\AThe /i, '').sub(/(?<= Building) .*\z/i, '')
    initials = name.split.reject { |word| word.casecmp?('and') }.map(&:first).join

    [building.code, building.full_name, name, initials].uniq.flat_map do |label|
      ["#{label} #{room_code}", "#{label}_#{room_code}"]
    end
  end
end
