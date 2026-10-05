# frozen_string_literal: true
require 'json'
require 'rack'
require 'rack/lint'
require 'rack/mock'
# A host adapter reconstructs the owned-runtime transport. Rack itself is still
# Ruby here: this is a response data contract, not a native Rack implementation.
STDIN.each_line do |line|
  graph = JSON.parse(line).fetch('value')
  nodes = graph.fetch('nodes')
  objects = nodes.map do |node|
    case node.fetch('kind')
    when 'array' then []
    when 'hash' then {}
    when 'string'
      value = [node.fetch('value')].pack('H*').force_encoding(Encoding::UTF_8)
      node.fetch('frozen') ? value.freeze : value
    else raise 'unexpected heap node'
    end
  end
  resolve = lambda do |item|
    if item.key?('ref') then objects.fetch(item.fetch('ref'))
    elsif item.fetch('kind') == 'integer' then Integer(item.fetch('value'))
    else item.fetch('value')
    end
  end
  nodes.each_with_index do |node,i|
    if node['kind']=='array'
      node.fetch('items').each { |item| objects[i] << resolve.call(item) }
    elsif node['kind']=='hash'
      node.fetch('entries').each { |k,v| objects[i][resolve.call(k)] = resolve.call(v) }
    end
    objects[i].freeze if node.fetch('frozen')
  end
  response=objects.fetch(graph.fetch('root'))
  status,headers,body=Rack::Lint.new(->(_env) {response}).call(Rack::MockRequest.env_for('/'))
  bytes=0; body.each { |chunk| bytes += chunk.bytesize }; body.close if body.respond_to?(:close)
  raise 'content-length mismatch' unless Integer(headers.fetch('content-length'))==bytes
  puts JSON.generate({lint:'passed',rack_version:Rack.release,status:status,body_bytes:bytes})
end
