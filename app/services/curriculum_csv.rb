# frozen_string_literal: true

require 'csv'
require 'csv_helper'

# Shared CSV handling for the framework and curriculum editors. A single invalid
# row rolls back the import, even when another row already updated its parent.
class CurriculumCsv
  class InvalidRow < StandardError; end

  def export
    CSV.generate do |csv|
      csv << self.class::HEADERS
      export_rows do |values|
        csv << CsvHelper.escape_spreadsheet_formulas(values)
      end
    end
  end

  def import(path)
    @results = { success: [], ignored: [], errors: [] }
    @seen = {}
    rows = read_rows(path)
    validate_import(rows)
    return @results if @results[:errors].any?

    ApplicationRecord.transaction(requires_new: true) do
      prepare_import(rows)
      next if @results[:errors].any?

      # Allow rows to be reordered by a spreadsheet. Import parents before their children.
      rows.sort_by { |row| self.class::TYPES.index(row['row_type']) || self.class::TYPES.length }.each do |row|
        import_row(row)
      end
      raise ActiveRecord::Rollback if @results[:errors].any?
    end
    @results[:success].clear if @results[:errors].any?
    @results
  rescue CSV::MalformedCSVError, InvalidRow => e
    @results[:errors] << { row: {}, message: e.message }
    @results
  end

  private

  def validate_import(_rows); end

  def read_rows(path)
    data = File.read(path, encoding: 'UTF-8').delete_prefix("\uFEFF")
    raise InvalidRow, 'Save the CSV as UTF-8 and try again.' unless data.valid_encoding?

    table = CSV.parse(data, headers: true, skip_blanks: true, header_converters: ->(key) { key.to_s.strip.downcase.tr(' ', '_') })
    missing = self.class::HEADERS - table.headers
    raise InvalidRow, "Missing columns: #{missing.join(', ')}" if missing.any?
    raise InvalidRow, 'Column names must be unique.' unless table.headers.uniq == table.headers

    rows = []
    table.each_with_index do |row, index|
      next if row.fields.all?(&:blank?)

      raise InvalidRow, "Unexpected extra cells in row #{index + 2}." if row.headers.include?(nil)

      values = row.to_h.transform_values { |value| CsvHelper.unescape_spreadsheet_formula(value) }
      values['row_type'] = values['row_type'].to_s.strip.downcase
      values['row'] = index + 2
      rows << values
    end
    raise InvalidRow, 'The CSV has no data rows.' if rows.empty?

    rows
  end

  def import_row(row)
    with_row_errors(row) do |summary|
      raise InvalidRow, "Unknown row type '#{row['row_type']}'." unless self.class::TYPES.include?(row['row_type'])

      record = record_for(row)
      if record.new_record? || record.changed?
        message = record.new_record? ? 'Created' : 'Updated'
        record.save!
        @results[:success] << { row: summary, message: message }
      else
        @results[:ignored] << { row: summary, message: 'Unchanged' }
      end
    end
  end

  def with_row_errors(row)
    summary = row.slice('row', 'row_type', 'course_code', 'unit_code', 'skill_code', 'rank')
    yield summary
  rescue InvalidRow, ActiveRecord::RecordInvalid => e
    @results[:errors] << { row: summary, message: "#{e.message} No changes were saved." }
  end

  def unique_row!(row, *keys)
    identity = [row['row_type'], *keys]
    raise InvalidRow, "Duplicate of row #{@seen[identity]}." if @seen.key?(identity)

    @seen[identity] = row['row']
  end

  def update_details(record, row)
    record.name = row['name'] if row['name'].present?
    record.description = row['description'] if row['description'].present?
    record
  end

  def number(row, key, minimum: 1)
    value = row[key].to_s.strip
    unless value.match?(/\A\d+\z/) && value.to_i.between?(minimum, 2_147_483_647)
      raise InvalidRow, "#{key} must be a whole number from #{minimum} to 2147483647."
    end

    value.to_i
  end
end
