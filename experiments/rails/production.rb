# frozen_string_literal: true
require 'json'
require 'net/http'
require 'cgi'
require 'socket'
require 'objspace'
require 'digest'
action, mode, jit, concurrency = ARGV
concurrency = Integer(concurrency)
steady = ENV['TUMBLER_STEADY'] == '1'
if steady
  require '/tumbler/experiments/rails/steady_support'
  client_cpu = Integer(ENV.fetch('TUMBLER_CLIENT_CPU'))
  server_cpu = Integer(ENV.fetch('TUMBLER_SERVER_CPU'))
  raise 'server/client CPUs must differ' if client_cpu == server_cpu
  TumblerSteady.pin(client_cpu)
end
profile_kind = ENV['TUMBLER_PROFILE']
if profile_kind
  raise 'invalid profiling mode' unless steady && %w[cpu object].include?(profile_kind)
  require 'stackprof'
  # YJIT stacks must be collected at a VM-safe postponed job, not in SIGPROF.
  StackProf.use_postponed_job!
  profiler_version = Gem.loaded_specs.fetch('stackprof').version.to_s
  raise 'profiler version mismatch' unless profiler_version == '0.2.28'
end
route = ENV.fetch('TUMBLER_ROUTE', 'mix')
raise 'invalid route selection' unless %w[mix index detail].include?(route)
path_for = ->(i) { route == 'index' || (route == 'mix' && i.even?) ? '/products' : '/products/1' }
reader, writer = IO.pipe
pid = fork do
  reader.close
  begin
    TumblerSteady.pin(server_cpu) if steady
    $stdout.reopen('/tmp/tumbler-server.log', 'w')
    $stderr.reopen($stdout)
    require File.expand_path('config/application.rb', Dir.pwd)
    Rails.application.config.yjit = jit == 'yjit'
    Rails.application.initialize!
    raise 'JIT configuration mismatch' unless RubyVM::YJIT.enabled? == (jit == 'yjit')
    stats = -> { {} }
    installed = []
    if ENV['TUMBLER_TEMPLATE_UNIT']
      require '/tumbler/compiler/template_sinks'
      tag_source = Gem::Specification.find_by_name('actionview').full_gem_path + '/lib/action_view/helpers/tag_helper.rb'
      Tumbler::ClassLoader.install(ENV.fetch('TUMBLER_TEMPLATE_UNIT'), source: tag_source)
      plan = Tumbler::TemplateSinks.install(ENV.fetch('TUMBLER_TEMPLATE_PLAN'))
      installed << "precompiled product template: #{plan.fetch('sites').length} consumed link site"
      stats = TumblerClassNative.method(:stats)
    end
    if ENV['TUMBLER_OUTPUT_BUFFER_UNIT']
      require '/tumbler/compiler/class_loader'
      source = Gem::Specification.find_by_name('actionview').full_gem_path + '/lib/action_view/buffers.rb'
      info = Tumbler::ClassLoader.install(ENV.fetch('TUMBLER_OUTPUT_BUFFER_UNIT'), source: source)
      installed.concat((info[:manifest]['methods'].map { |m| m['name'] } + info[:manifest].fetch('aliases', {}).keys).map { |name| "OutputBuffer##{name}" })
      stats = TumblerClassNative.method(:stats)
    end
    if ENV['TUMBLER_PRODUCT_RENDERER']
      require '/tumbler/experiments/rails/product_renderer'
      renderer = TumblerProductRenderer.new
      ApplicationHelper.define_method(:tumbler_product_row) { |product| renderer.render(self, product) }
      template = Rails.root.join('app/views/products/index.html.erb')
      original = File.read(template)
      row = "    <div>\n      <%= link_to product.name, product_path(product.id) %>\n    </div>"
      raise 'unexpected original product template' unless original.scan(row).length == 1
      File.write(template, original.sub(row, '    <%= raw tumbler_product_row(product) %>'))
      if ENV['TUMBLER_PRODUCT_RENDERER'] != 'ruby'
        require '/tumbler/compiler/class_loader'
        info = Tumbler::ClassLoader.install(ENV.fetch('TUMBLER_RENDERER_UNIT'), source: '/tumbler/experiments/rails/product_renderer.rb')
        installed.concat(info[:manifest]['methods'].map { |m| "TumblerProductRenderer##{m['name']}" })
        stats = TumblerClassNative.method(:stats)
      end
    end
    if mode != 'ruby'
      require '/tumbler/compiler/class_loader'
      dispatch = %w[context direct fused-direct].include?(mode)
      entry = %w[bridge lexical rooted].include?(mode)
      boundary = %w[boundary-base boundary-shadow boundary-ordinary boundary-combined].include?(mode)
      boundary_units = ENV.fetch('TUMBLER_BOUNDARY_UNITS', '/tumbler/build/rails-boundary')
      controller = boundary ? "#{boundary_units}/controller-#{mode.delete_prefix('boundary-')}" : entry ? "/tumbler/build/rails-entry/controller-#{mode}" : dispatch ? "/tumbler/build/rails-dispatch/controller-#{mode == 'context' ? 'context' : 'direct'}" : '/tumbler/build/rails-class/controller'
      info = Tumbler::ClassLoader.install(controller, source: Rails.root.join('app/controllers/products_controller.rb').to_s)
      installed.concat(info[:manifest]['methods'].map { |m| "ProductsController##{m['name']}" })
      raise 'private callback visibility lost' unless ProductsController.private_method_defined?(:set_product)
      if boundary || entry || dispatch || %w[generic fused].include?(mode)
        source = Gem::Specification.find_by_name('actionview').full_gem_path + '/lib/action_view/helpers/tag_helper.rb'
        directory = boundary ? "#{boundary_units}/tag-#{mode.delete_prefix('boundary-')}" : entry ? "/tumbler/build/rails-entry/tag-#{mode}" : dispatch ? "/tumbler/build/rails-dispatch/tag-#{mode}" : "/tumbler/build/rails-class/tag-#{mode == 'fused' ? 'fused' : 'generic'}"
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
        affinity_before = TumblerSteady.snapshot(server_cpu) if steady
        before = {memory: memory.call, stats: stats.call, gc: GC.stat,
                  affinity: affinity_before, allocated: GC.stat(:total_allocated_objects), cpu: Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)}
        raise 'profiler failed to start' if profile_kind && !StackProf.start(mode: profile_kind.to_sym, interval: 1000)
        [200, {'content-type'=>'application/json'}, ['{}']]
      when '/__tumbler/stop'
        cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - before[:cpu]
        allocated = GC.stat(:total_allocated_objects) - before[:allocated]
        if profile_kind
          StackProf.stop
          data = StackProf.results
          profile = data.slice(:version, :mode, :interval, :samples, :gc_samples, :missed_samples, :metadata)
          profile[:frames] = data[:frames].map { |id, frame| frame.merge(id: id) }
        end
        gc = GC.stat
        after_burst = memory.call
        GC.start
        result = {ruby: RUBY_DESCRIPTION, rails: Rails.version, puma: Gem.loaded_specs['puma'].version.to_s,
                  yjit: RubyVM::YJIT.enabled?, mode: mode, installed: installed, production: Rails.env.production?,
                  cpu_seconds: cpu, allocated_objects: allocated, gc_count: gc[:count] - before[:gc][:count],
                  gc_time_ms: gc[:time] - before[:gc][:time], before: before[:memory], after_burst: after_burst,
                  after_gc: memory.call, native_before: before[:stats], native_after: stats.call,
                  test_gems_loaded: %w[debug capybara selenium-webdriver].select { |name| Gem.loaded_specs.key?(name) },
                  profiler_loaded: !!defined?(StackProf), diagnostic_only: !!profile_kind, profile: profile,
                  profiler_version: profiler_version,
                  profile_sampling: profile_kind ? 'postponed CPU jobs; allocation tracepoint' : nil,
                  server_affinity_before: before[:affinity], server_affinity_after: steady ? TumblerSteady.snapshot(server_cpu) : nil,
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
  warmup = Integer(ENV.fetch('TUMBLER_WARMUP', '200'))
  warmup.times do |i|
    response = http.get(path_for.call(i))
    raise 'warmup failed' unless response.code == '200'
  end
  http.get('/__tumbler/start')
  count = Integer(ENV.fetch('TUMBLER_REQUESTS', action == 'benchmark' ? '500' : '20'))
  rate = Integer(ENV.fetch('TUMBLER_RATE', '250'))
  raise 'invalid load parameters' unless count.positive? && warmup.positive? && rate.positive?
  client_affinity_before = TumblerSteady.snapshot(client_cpu) if steady
  jobs = Queue.new
  count.times { |i| jobs << i }
  timings, service, lateness, worker_affinity = [], [], [], []
  start = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.05
  threads = concurrency.times.map do
    Thread.new do
      worker_affinity << TumblerSteady.snapshot(client_cpu) if steady
      connection = Net::HTTP.new('127.0.0.1', 9293, nil)
      connection.read_timeout = 5
      connection.start do
        loop do
          i = jobs.pop(true) rescue break
          deadline = start + i.fdiv(rate)
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          sleep(deadline - now) if now < deadline
          sent = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          response = connection.get(path_for.call(i))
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
                warmup_requests: warmup, route: route,
                client_worker_affinity: worker_affinity,
                client_affinity_before: client_affinity_before, client_affinity_after: steady ? TumblerSteady.snapshot(client_cpu) : nil,
                transport: 'HTTP/1.1 keep-alive over container-local TCP, client process separate from server')
  puts JSON.generate(result)
ensure
  Process.kill('TERM', pid) rescue nil
  Process.wait(pid) rescue nil
end
