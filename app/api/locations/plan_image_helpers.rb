require 'digest'

module Locations
  module PlanImageHelpers
    def send_plan_image(key, revalidate: false)
      path = RoomPlanImage.path(key)
      error!({ error: 'Plan image unavailable.' }, 404) unless path && File.file?(path)

      content_type RoomPlanImage::TYPES.fetch(File.extname(key).delete_prefix('.'))
      header 'Content-Disposition', 'attachment'
      env['locations.plan_cache_control'] = revalidate ? 'private, no-cache' : 'private, no-store'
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

    def apply_plan_cache_control
      # Grape sets Cache-Control to no-cache when it builds the streaming response.
      cache_control = env['locations.plan_cache_control']
      header 'Cache-Control', cache_control if cache_control
    end
  end
end
