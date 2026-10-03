# frozen_string_literal: true

def response_get(title, text)
  cost = response_cost(title, text)
  page = self.response_page(title, text)
  length = page.bytesize
  [page, length, cost]
end

def response_head(title, text)
  cost = response_cost(title, text)
  length = response_length(title, text)
  [nil, length, cost]
end

def fusion_length(title, text)
  page = response_page(title, text)
  page.bytesize
end

def response_rack_get(title, text)
  cost = response_cost(title, text)
  page = response_page(title, text)
  length = page.bytesize
  headers = { 'content-type' => 'text/html; charset=utf-8',
              'content-length' => length.to_s, 'x-render-cost' => cost.to_s }
  [200, headers, [page]]
end

def response_rack_head(title, text)
  cost = response_cost(title, text)
  length = response_length(title, text)
  headers = { 'content-type' => 'text/html; charset=utf-8',
              'content-length' => length.to_s, 'x-render-cost' => cost.to_s }
  [200, headers, []]
end
