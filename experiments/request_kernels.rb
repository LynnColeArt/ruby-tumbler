# frozen_string_literal: true

def response_page(title_html, text_html)
  header = "<h1>#{title_html}</h1>"
  body = "<p>#{text_html}</p>"
  header + body
end

def response_length(title_html, text_html)
  header = "<h1>#{title_html}</h1>"
  body = "<p>#{text_html}</p>"
  output = header + body
  length = output.bytesize
  length
end

def response_cost(title_html, text_html)
  header = "<h1>#{title_html}</h1>"
  body = "<p>#{text_html}</p>"
  output = header + body
  length = output.bytesize
  budget = length * 2
  if budget > 4096
    budget + 128
  else
    budget + 32
  end
end
