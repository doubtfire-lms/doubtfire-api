module PaginationHelpers
  extend Grape::API::Helpers

  params :pagination do |options|
    options ||= {}
    page_options = { type: Integer, values: ->(value) { value.positive? } }
    page_options[:default] = 1 unless options[:optional_page]

    optional :page, **page_options
    optional :per_page, type: Integer, default: options.fetch(:per_page, 25),
                        values: 1..options.fetch(:max_per_page, 100)
  end

  def present_page(scope, entity:, key: :items)
    page = params[:page]
    per_page = params[:per_page]

    present key, scope.offset((page - 1) * per_page).limit(per_page), with: entity
    present :page, page
    present :per_page, per_page
    present :total, scope.except(:order).count
  end
end
