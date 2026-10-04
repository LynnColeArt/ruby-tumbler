# frozen_string_literal: true
require 'json'
require 'net/http'
require 'cgi'
require 'socket'
require 'objspace'
require 'digest'
action, mode, jit, concurrency = ARGV
concurrency = Integer(concurrency)
reader, writer = IO.pipe
pid = fork do
  reader.close
  begin
    $stdout.reopen('/tmp/tumbler-server.log', 'w')
    $stderr.reopen($stdout)
    require File.expand_path('config/application.rb', Dir.pwd)
    Rails.application.config.yjit = jit == 'yjit'
    Rails.application.initialize!
    raise 'JIT configuration mismatch' unless RubyVM::YJIT.enabled? == (jit == 'yjit')
    stats = -> { {} }
    installed = []
    if mode != 'ruby'
      require '/tumbler/compiler/class_loader'
      dispatch = %w[context direct fused-direct].include?(mode)
      entry = %w[bridge lexical rooted].include?(mode)
      boundary = %w[boundary-base boundary-shadow boundary-ordinary boundary-combined].include?(mode)
      controller = boundary ? "/tumbler/build/rails-boundary/controller-#{mode.delete_prefix('boundary-')}" : entry ? "/tumbler/build/rails-entry/controller-#{mode}" : dispatch ? "/tumbler/build/rails-dispatch/controller-#{mode == 'context' ? 'context' : 'direct'}" : '/tumbler/build/rails-class/controller'
      info = Tumbler::ClassLoader.install(controller, source: Rails.root.join('app/controllers/products_controller.rb').to_s)
      installed.concat(info[:manifest]['methods'].map { |m| "ProductsController##{m['name']}" })
      raise 'private callback visibility lost' unless ProductsController.private_method_defined?(:set_product)
      if boundary || entry || dispatch || %w[generic fused].include?(mode)
        source = Gem::Specification.find_by_name('actionview').full_gem_path + '/lib/action_view/helpers/tag_helper.rb'
        directory = boundary ? "/tumbler/build/rails-boundary/tag-#{mode.delete_prefix('boundary-')}" : entry ? "/tumbler/build/rails-entry/tag-#{mode}" : dispatch ? "/tumbler/build/rails-dispatch/tag-#{mode}" : "/tumbler/build/rails-class/tag-#{mode == 'fused' ? 'fused' : 'generic'}"
        info = Tumbler::ClassLoader.install(directory, source: source)
        installed.concat(info[:manifest]['methods'].map { |m| "TagBuilder##{m['name']}" })
        stats = TumblerClassNative.method(:stats)
      end
    end
    memory = -> do
      data = File.read('/proc/self/status')
      {rss_kib: data[/^VmRSS:\s+(\d+)/, 1].to_i, peak_rss_kib: data[/^VmHWM:\s+(\d+)/, 1].to_i,
       live_objects: GC.stat(:heap_live_slots), ruby_object_bytes: ObjectSpace.memsize_of_all}
    end
    before = nil
    app = ->(env) do
      case env['PATH_INFO']
      when '/__tumbler/start'
        GC.start
        before = {memory: memory.call, stats: stats.call, gc: GC.stat,
                  allocated: GC.stat(:total_allocated_objects), cpu: Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)}
        [200, {'content-type'=>'application/json'}, ['{}']]
      when '/__tumbler/stop'
        cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - before[:cpu]
        allocated = GC.stat(:total_allocated_objects) - before[:allocated]
        gc = GC.stat
        after_burst = memory.call
        GC.start
        result = {ruby: RUBY_DESCRIPTION, rails: Rails.version, puma: Gem.loaded_specs['puma'].version.to_s,
                  yjit: RubyVM::YJIT.enabled?, mode: mode, installed: installed, production: Rails.env.production?,
                  cpu_seconds: cpu, allocated_objects: allocated, gc_count: gc[:count] - before[:gc][:count],
                  gc_time_ms: gc[:time] - before[:gc][:time], before: before[:memory], after_burst: after_burst,
                  after_gc: memory.call, native_before: before[:stats], native_after: stats.call,
                  test_gems_loaded: %w[debug capybara selenium-webdriver].select { |name| Gem.loaded_specs.key?(name) },
                  yjit_code: RubyVM::YJIT.runtime_stats&.slice(:inline_code_size, :outlined_code_size, :yjit_alloc_size)}
        [200, {'content-type'=>'application/json'}, [JSON.generate(result)]]
      else
        Rails.application.call(env)
      end
    end
    require 'puma'
    server = Puma::Server.new(app, nil, min_threads: 1, max_threads: 4)
    server.add_tcp_listener('127.0.0.1', 9293)
    server.run
    writer.puts 'ready'
    writer.close
    sleep
  rescue Exception => e
    writer.puts "error: #{e.full_message}"
    writer.close
    exit! 1
  end
end
writer.close
begin
  raise 'server startup timeout' unless IO.select([reader], nil, nil, 30)
  ready = reader.gets
  raise ready.to_s unless ready == "ready\n"
  reader.close
  http = Net::HTTP.new('127.0.0.1', 9293, nil)
  http.start
  cookies = {}
  request = ->(method, path, fields = nil) do
    req = Net::HTTP.const_get(method.capitalize).new(path)
    req['Cookie'] = cookies.map { |k,v| "#{k}=#{v}" }.join('; ')
    req.set_form_data(fields) if fields
    response = http.request(req)
    (response.get_fields('set-cookie') || []).each do |cookie|
      k,v = cookie.split(';', 2)[0].split('=', 2)
      cookies[k] = v
    end
    response
  end
  checks = 0
  check = ->(condition, label) { raise "Failed #{mode}: #{label}" unless condition; checks += 1 }
  token = ->(body) do
    value = body[/name="csrf-token" content="([^"]+)"/, 1] || body[/name="authenticity_token"[^>]*value="([^"]+)"/, 1]
    raise 'missing real CSRF token' unless value
    CGI.unescapeHTML(value)
  end
  normalize = ->(body) { body.gsub(/(name="csrf-token" content=")[^"]+/, '\1TOKEN').gsub(/(name="authenticity_token"[^>]*value=")[^"]+/, '\1TOKEN') }
  index = request.call('get', '/products')
  check.call(index.code == '200' && index.body.include?('Product 99'), 'index')
  index_hash = Digest::SHA256.hexdigest(normalize.call(index.body))
  detail = request.call('get', '/products/1')
  check.call(detail.code == '200' && detail.body.include?('Product 0'), 'detail')
  detail_hash = Digest::SHA256.hexdigest(normalize.call(detail.body))
  check.call(request.call('get', '/products/999999').code == '404', 'missing record')
  check.call(request.call('get', '/products/new').code == '302', 'write authentication')
  check.call(request.call('post', '/session', {'email_address'=>'probe@example.test', 'password'=>'tumbler-password'}).code == '422', 'CSRF enforced')
  form = request.call('get', '/session/new')
  response = request.call('post', '/session', {'email_address'=>'probe@example.test', 'password'=>'wrong', 'authenticity_token'=>token.call(form.body)})
  check.call(response.code == '302' && response['location'].end_with?('/session/new'), 'invalid login')
  form = request.call('get', '/session/new')
  response = request.call('post', '/session', {'email_address'=>'probe@example.test', 'password'=>'tumbler-password', 'authenticity_token'=>token.call(form.body)})
  check.call(response.code == '302' && !response['location'].end_with?('/session/new'), 'valid login')
  form = request.call('get', '/products/new')
  check.call(form.code == '200', 'authenticated form')
  response = request.call('post', '/products', {'product[name]'=>'', 'authenticity_token'=>token.call(form.body)})
  check.call(response.code == '422', 'validation')
  literal = "x'); DROP TABLE products; -- <script>alert(1)</script>"
  response = request.call('post', '/products', {'product[name]'=>literal, 'authenticity_token'=>token.call(form.body)})
  check.call(response.code == '302', 'create literal input')
  path = URI(response['location']).path
  page = request.call('get', path)
  check.call(page.code == '200' && page.body.include?('&lt;script&gt;') && !page.body.include?('<script>alert(1)'), 'escaping')
  response = request.call('patch', path, {'product[name]'=>'Updated', 'authenticity_token'=>token.call(page.body)})
  check.call(response.code == '302' && request.call('get', path).body.include?('Updated'), 'update')
  page = request.call('get', path)
  response = request.call('delete', path, {'authenticity_token'=>token.call(page.body)})
  check.call(response.code == '302' && request.call('get', path).code == '404', 'delete')
  page = request.call('get', '/products')
  response = request.call('delete', '/session', {'authenticity_token'=>token.call(page.body)})
  check.call(response.code == '303' && request.call('get', '/products/new').code == '302', 'logout')
  http.finish
  http = Net::HTTP.new('127.0.0.1', 9293, nil)
  http.start
  200.times do |i|
    response = http.get(i.even? ? '/products' : '/products/1')
    raise 'warmup failed' unless response.code == '200'
  end
  http.get('/__tumbler/start')
  count = action == 'benchmark' ? 500 : 20
  rate = 250
  jobs = Queue.new
  count.times { |i| jobs << i }
  timings, service, lateness = [], [], []
  start = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.05
  threads = concurrency.times.map do
    Thread.new do
      connection = Net::HTTP.new('127.0.0.1', 9293, nil)
      connection.read_timeout = 5
      connection.start do
        loop do
          i = jobs.pop(true) rescue break
          deadline = start + i.fdiv(rate)
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          sleep(deadline - now) if now < deadline
          sent = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          response = connection.get(i.even? ? '/products' : '/products/1')
          raise 'load request failed' unless response.code == '200'
          finished = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          timings << (finished - deadline) * 1000
          service << (finished - sent) * 1000
          lateness << (sent - deadline) * 1000
        end
      end
    end
  end
  threads.each(&:value)
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
  result = JSON.parse(http.get('/__tumbler/stop').body)
  http.finish
  percentiles = ->(values) { a=values.sort; {p50: a[(a.length*0.5).ceil-1], p95: a[(a.length*0.95).ceil-1], p99: a[(a.length*0.99).ceil-1]} }
  result.merge!(checks: checks, requests: count, concurrency: concurrency, offered_rps: rate, wall_seconds: elapsed,
                latency_ms: percentiles.call(timings), service_latency_ms: percentiles.call(service),
                dispatch_lateness_ms: percentiles.call(lateness), content_hashes: {index: index_hash, detail: detail_hash},
                transport: 'HTTP/1.1 keep-alive over container-local TCP, client process separate from server')
  puts JSON.generate(result)
ensure
  Process.kill('TERM', pid) rescue nil
  Process.wait(pid) rescue nil
end
