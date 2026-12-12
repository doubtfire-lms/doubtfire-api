require 'nokogiri'

class RoomPlanImage
  class Invalid < StandardError; end

  TYPES = { 'png' => 'image/png', 'jpg' => 'image/jpeg', 'webp' => 'image/webp', 'svg' => 'image/svg+xml' }.freeze
  FILE_KEY = %r{\A(?:floor-plans|room-layouts)/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\.(?:png|jpg|webp|svg)\z}

  def self.with_upload(file, directory)
    return yield(nil) unless file

    raise Invalid, 'Plans must be 10 MB or smaller.' if file.size > 10.megabytes

    extension = upload_extension(file.path)
    raise Invalid, 'Choose a valid PNG, JPEG, WebP or SVG plan.' unless extension

    key = "#{directory}/#{SecureRandom.uuid}.#{extension}"
    destination = path(key)
    FileUtils.mkdir_p(File.dirname(destination))
    FileUtils.copy_file(file.path, destination)
    result = yield(key)
    saved = true
    result
  ensure
    delete(key) if key && !saved
  end

  def self.path(key)
    File.join(FileHelper.student_work_dir, key) if FILE_KEY.match?(key.to_s)
  end

  def self.delete(key)
    destination = path(key)
    FileUtils.rm_f(destination) if destination
  rescue SystemCallError => e
    Rails.logger.warn("Unable to remove plan image: #{e.class}")
  end

  def self.upload_extension(path)
    mime = MimeCheckHelpers.mime_type(path).split(';').first
    return TYPES.key(mime) if %w[image/png image/jpeg image/webp].include?(mime)
    return unless %w[image/svg+xml application/xml text/xml text/plain].include?(mime)

    # CAD exports can declare the SVG DTD. Parse without loading it or substituting entities.
    document = Nokogiri::XML(File.binread(path)) { |config| config.strict.nonet }
    'svg' if document.root&.name == 'svg' && document.root.namespace&.href == 'http://www.w3.org/2000/svg'
  rescue Nokogiri::XML::SyntaxError
    nil
  end
end
