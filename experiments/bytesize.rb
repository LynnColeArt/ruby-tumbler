# frozen_string_literal: true

def staged_bytesize(title_html, text_html)
  header = "<h1>#{title_html}</h1>"
  body = "<p>#{text_html}</p>"
  output = header + body
  output.bytesize
end

def flat_bytesize(title_html, text_html)
  "<h1>#{title_html}</h1><p>#{text_html}</p>".bytesize
end

# Control: materialize the compiled staged output and query it from the caller.
def bytesize_materialized_page(title_html, text_html)
  header = "<h1>#{title_html}</h1>"
  body = "<p>#{text_html}</p>"
  header + body
end
