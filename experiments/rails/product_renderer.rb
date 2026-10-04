# frozen_string_literal: true
# A staged version of the existing product row. Rails still owns URL generation,
# link escaping, and marking the completed row safe in the surrounding ERB.
class TumblerProductRenderer
  def render(view, product)
    url = view.product_path(product.id)
    link = view.link_to(product.name, url)
    escaped = String.new(link)
    opening = "<div>\n      "
    content = "#{escaped}"
    closing = "\n    </div>"
    opening + content + closing
  end
end
