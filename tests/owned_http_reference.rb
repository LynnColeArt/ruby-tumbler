# A matched single-worker socket adapter, not a Puma comparison.
require 'socket'
require 'json'
require 'stringio'
require 'time'
require_relative 'owned_http_fixture'
def date_line
  now = Time.now.to_i
  if @date_time != now
    @date_time = now
    @date_line = "date: #{Time.at(now).utc.httpdate}\r\n"
  end
  @date_line
end
def serve(socket, app, port)
  failed = false
  socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
  body = nil
  committed = false
  active = true
  begin
    request = socket.gets("\r\n\r\n", 8193)
    raise 'request header' unless request&.end_with?("\r\n\r\n") && request.bytesize <= 8192
    lines = request.split("\r\n")
    method, target, version = lines.shift.split(' ')
    raise 'request line' unless version == 'HTTP/1.1'
    path, query = target.split('?', 2)
    fields = lines.to_h { |line| k, v = line.split(':', 2); [k.downcase, v.strip] }
    length = Integer(fields.fetch('content-length', '0'))
    input = length.zero? ? '' : socket.read(length)
    raise 'request body' unless input && input.bytesize == length
    env = {'REQUEST_METHOD'=>method, 'SCRIPT_NAME'=>'', 'PATH_INFO'=>path, 'QUERY_STRING'=>query || '',
           'SERVER_NAME'=>'127.0.0.1', 'SERVER_PORT'=>port.to_s, 'SERVER_PROTOCOL'=>version,
           'rack.url_scheme'=>'http', 'rack.input'=>StringIO.new(input.b), 'rack.errors'=>StringIO.new}
    fields.each { |k,v| env[%w[content-type content-length].include?(k) ? k.upcase.tr('-', '_') : 'HTTP_' + k.upcase.tr('-', '_')] = v }
    status, headers, body = app.call(env)
    raise 'status' unless status.is_a?(Integer) && (200..599).cover?(status)
    raise 'headers' unless headers.is_a?(Hash) && !headers.frozen?
    raise 'body' unless body.respond_to?(:each)
    wire = "HTTP/1.1 #{status} Response\r\n"
    limit = nil
    headers.each do |key,value|
      raise 'header name' unless key.is_a?(String) && key.match?(/\A[!\#$%&'*+\-.^_`|~0-9a-z]+\z/) && !%w[status connection transfer-encoding].include?(key)
      raise 'bodyless headers' if [204,304].include?(status) && %w[content-type content-length].include?(key)
      values = value.is_a?(Array) ? value : [value]
      values.each do |item|
        raise 'header value' unless item.is_a?(String) && !item.match?(/[\x00-\x08\x0a-\x1f\x7f]/)
        if key == 'content-length'
          raise 'content-length' if value.is_a?(Array) || !item.match?(/\A[0-9]+\z/)
          limit = Integer(item)
        end
        wire << "#{key}: #{item}\r\n" unless key.start_with?('rack.')
      end
    end
    no_body = method == 'HEAD' || [204,205,304].include?(status)
    raise '205 length' if status==205 && limit && !limit.zero?
    wire << date_line unless headers.key?('date')
    chunked = !limit && !no_body
    wire << "transfer-encoding: chunked\r\n" if chunked
    wire << "connection: close\r\n\r\n"
    committed = true
    socket.write(wire)
    sent = 0
    begin
      unless no_body
        body.each do |chunk|
          raise IOError, 'inactive consumer' unless active
          raise TypeError unless chunk.is_a?(String)
          raise 'long body' if limit && chunk.bytesize > limit - sent
          unless chunk.empty?
            socket.write(chunk.bytesize.to_s(16) + "\r\n") if chunked
            socket.write(chunk)
            socket.write("\r\n") if chunked
            sent += chunk.bytesize
          end
          nil
        rescue SystemCallError => error
          raise IOError, error.message
        end
        raise 'short body' if limit && sent != limit
      end
    ensure
      active = false
      closing, body = body, nil
      closing.close if closing.respond_to?(:close)
    end
    socket.write("0\r\n\r\n") if chunked
  rescue StandardError
    failed = true
    socket.write("HTTP/1.1 500 Error\r\n#{date_line}content-length: 0\r\nconnection: close\r\n\r\n") unless committed
  ensure
    active = false
    begin
      body.close if body.respond_to?(:close)
    rescue StandardError
      # The response is already an error; close is still invoked once.
    end
    socket.close
  end
  failed
end
mode, warm, requests, stress = ARGV
warm, requests = Integer(warm), Integer(requests)
GC.stress = stress == '1'
app = HttpApplication.new
listener = TCPServer.new('127.0.0.1', 0)
puts JSON.generate(port: listener.addr[1]); STDOUT.flush
start = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
allocated = GC.stat(:total_allocated_objects); collected = GC.stat(:count)
errors = 0
(warm + requests).times do |index|
  socket = listener.accept
  errors += 1 if serve(socket, app, listener.addr[1])
  if index + 1 == warm
    GC.start
    allocated = GC.stat(:total_allocated_objects); collected = GC.stat(:count)
    start = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    errors = 0
  end
end
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - start
rss = File.read('/proc/self/status')[/^VmHWM:\s+(\d+)/,1].to_i
puts JSON.generate(requests: requests, errors: errors, cpu_seconds: cpu,
                   allocations: GC.stat(:total_allocated_objects)-allocated, collections: GC.stat(:count)-collected,
                   max_rss_kib: rss)
