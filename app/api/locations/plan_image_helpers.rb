require 'digest'

module Locations
  module PlanImageHelpers
    def send_plan_image(key, revalidate: false)
      path = RoomPlanImage.path(key)
      error!({ error: 'Plan image unavailable.' }, 404) unless path && File.file?(path)

      content_type RoomPlanImage::TYPES.fetch(File.extname(key).delete_prefix('.'))
      header 'Content-Disposition', 'attachment'
      header 'Cache-Control', revalidate ? 'private, no-cache' : 'private, no-store'
      if revalidate
        # Each upload has its own immutable file key. Rack handles the conditional response.
        header 'ETag', %(W/"#{Digest::SHA256.hexdigest(key)}")
        header 'Vary', 'Auth-Token, Username'
      end
      header 'Content-Security-Policy', "sandbox; default-src 'none'"
      header 'X-Content-Type-Options', 'nosniff'
      env['api.format'] = :binary
      sendfile path
    end
  end
end
