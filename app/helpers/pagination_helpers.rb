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

  def present_page(scope, entity: nil, key: :items, **metadata)
    page = params[:page]
    per_page = params[:per_page]
    offset = (page - 1) * per_page

    if scope.is_a?(Array)
      items = scope.slice(offset, per_page) || []
      total = scope.length
    else
      items = scope.offset(offset).limit(per_page)
      total = scope.except(:order).count
    end

    if entity
      present key, items, with: entity
    else
      present key, items
    end
    present :page, page
    present :per_page, per_page
    metadata.each { |name, value| present name, value }
    present :total, total
  end
end
