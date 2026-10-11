require 'rack'
require 'rack/lint'
require 'rack/mock'
require 'stringio'
require 'json'
require_relative 'owned_http_fixture'
rows = []
['/small','/stream','/echo','/empty','/reset','/cached','/cookies','/large','/missing'].each do |path|
  input = path == '/io' ? "abc\nd\n" : "\x00\xffbody".b
  env = Rack::MockRequest.env_for(path, method: 'POST', input: input)
  status, headers, body = Rack::Lint.new(HttpApplication.new).call(env)
  output = ''.b
  begin
    body.each { |part| output << part } unless [204,205,304].include?(status)
  ensure
    body.close
  end
  rows << {path: path, status: status, bytes: output.bytesize}
end
puts JSON.generate(rows)
