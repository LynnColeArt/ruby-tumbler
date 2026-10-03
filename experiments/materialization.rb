# frozen_string_literal: true

# Study inputs are already escaped HTML fragments. Neither method escapes them.
# flat_page is a hand-written candidate, NOT a compiler transformation. It is
# equivalent to staged_page only inside an adequately guarded pure region.
def staged_page(title_html, text_html)
  header = "<h1>#{title_html}</h1>"
  body = "<p>#{text_html}</p>"
  header + body
end

def flat_page(title_html, text_html)
  "<h1>#{title_html}</h1><p>#{text_html}</p>"
end
