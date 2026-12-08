require 'nokogiri'

class RoomPlanImage
  TYPES = { 'png' => 'image/png', 'jpg' => 'image/jpeg', 'svg' => 'image/svg+xml' }.freeze
  FILE_KEY = %r{\Aroom-layouts/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\.(png|jpg|svg)\z}
  SVG_ELEMENTS = %w[svg g title desc path line rect circle ellipse polyline polygon text tspan].freeze
  SVG_ATTRIBUTES = %w[id viewBox width height preserveAspectRatio x y dx dy x1 x2 y1 y2 cx cy r rx ry
                      d points transform fill fill-opacity fill-rule stroke stroke-width stroke-opacity
                      stroke-linecap stroke-linejoin stroke-dasharray opacity font-size font-family
                      font-weight text-anchor dominant-baseline].freeze

  def self.upload_extension(path)
    mime = MimeCheckHelpers.mime_type(path).split(';').first
    return TYPES.key(mime) if %w[image/png image/jpeg].include?(mime)
    return unless %w[image/svg+xml application/xml text/xml text/plain].include?(mime)

    'svg' if safe_svg?(path)
  end

  # Accept self-contained vector drawings. Paint values cannot reference other resources.
  def self.safe_svg?(path)
    xml = File.binread(path).force_encoding(Encoding::UTF_8)
    return false unless xml.valid_encoding? && !xml.match?(/<!DOCTYPE/i)

    encoding = xml[/\A(?:\uFEFF)?<\?xml\s+[^?]*encoding\s*=\s*['"]([^'"]+)['"]/i, 1]
    return false if encoding && !encoding.casecmp?('UTF-8')

    document = Nokogiri::XML(xml, nil, 'UTF-8') { |config| config.strict.nonet }
    return false unless document.root&.name == 'svg' && document.xpath('//processing-instruction()').empty?

    document.xpath('//*').all? do |node|
      node.namespace&.href == 'http://www.w3.org/2000/svg' && SVG_ELEMENTS.include?(node.name) &&
        node.attribute_nodes.all? do |attr|
          attr.namespace.nil? && SVG_ATTRIBUTES.include?(attr.name) &&
            (!%w[fill stroke].include?(attr.name) || attr.value.match?(/\A(?:#[a-f0-9]{3,8}|[a-z]+|rgba?\([\d.,% ]+\))\z/i))
        end
    end
  rescue Nokogiri::XML::SyntaxError
    false
  end
end
