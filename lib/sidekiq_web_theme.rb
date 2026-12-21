# frozen_string_literal: true

require 'sidekiq/web'

# Sidekiq renders this helper after its own stylesheet on every Web page.
module SidekiqWebTheme
  def display_custom_head
    style_tag 'ontrack.css'
    super
  end
end

Sidekiq::Web::Application.helpers(SidekiqWebTheme)
Sidekiq::Web.use Rack::Static,
                 urls: ['/ontrack.css'],
                 root: Rails.root.join('lib/assets/sidekiq'),
                 header_rules: [[:all, { 'cache-control' => 'private, no-cache' }]]
