# frozen_string_literal: true
require 'json'
require 'digest'
require 'objspace'
require 'stackprof' if ARGV.first == 'profile'
boot_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
require File.expand_path('config/environment.rb', Dir.pwd)
Rails.application.eager_load!
boot_seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - boot_start
Rails.logger = ActiveSupport::Logger.new(File::NULL)
ActiveRecord::Base.logger = Rails.logger
ActiveRecord::Schema.verbose = false
load Rails.root.join('db/schema.rb')
user = User.create!(email_address: 'probe@example.test', password: 'tumbler-password')
products = 100.times.map { |i| Product.create!(name: "Product #{i}") }
client = ActionDispatch::Integration::Session.new(Rails.application)
client.host! 'www.example.com'
checks = 0
check = ->(condition, label) { raise "Failed: #{label}" unless condition; checks += 1 }
client.get '/products'
check.call(client.response.status == 200 && client.response.body.include?('Product 99'), 'index renders database products')
client.get "/products/#{products.first.id}"
check.call(client.response.status == 200 && client.response.body.include?('Product 0'), 'detail')
client.get '/products/999999'
check.call(client.response.status == 404, 'missing record')
client.post '/products', params: {product: {name: 'Unauthorized'}}
check.call(client.response.status == 302 && !Product.exists?(name: 'Unauthorized'), 'authentication blocks writes')
client.post '/session', params: {email_address: user.email_address, password: 'wrong'}
check.call(client.response.status == 302 && Session.count == 0, 'invalid login')
client.post '/session', params: {email_address: user.email_address, password: 'tumbler-password'}
check.call(client.response.status == 302 && Session.count == 1, 'valid login creates session')
client.get '/products/new'
check.call(client.response.status == 200, 'authenticated form')
before = Product.count
client.post '/products', params: {product: {name: ''}}
check.call(client.response.status == 422 && Product.count == before, 'validation error')
literal = "x'); DROP TABLE products; -- <script>alert(1)</script>"
client.post '/products', params: {product: {name: literal}}
created = Product.find_by!(name: literal)
check.call(client.response.status == 302 && Product.count == before + 1, 'literal input saved')
client.get "/products/#{created.id}"
check.call(client.response.status == 200 && client.response.body.include?('&lt;script&gt;') && !client.response.body.include?('<script>alert(1)'), 'HTML escaping')
client.patch "/products/#{created.id}", params: {product: {name: 'Updated'}}
check.call(client.response.status == 302 && created.reload.name == 'Updated', 'update')
client.delete "/products/#{created.id}"
check.call(client.response.status == 302 && !Product.exists?(created.id), 'delete')
client.delete '/session'
check.call(client.response.status == 303 && Session.count == 0, 'logout')
client.get '/products/new'
check.call(client.response.status == 302, 'logout blocks private form')

def memory
  status = File.read('/proc/self/status')
  {rss_kib: status[/^VmRSS:\s+(\d+)/, 1].to_i,
   peak_rss_kib: status[/^VmHWM:\s+(\d+)/, 1].to_i,
   live_objects: GC.stat(:heap_live_slots), ruby_object_bytes: ObjectSpace.memsize_of_all}
end

result = {ruby: RUBY_DESCRIPTION, rails: Rails.version, yjit: RubyVM::YJIT.enabled?,
          boot_seconds: boot_seconds, checks: checks, products: Product.count,
          environment: Rails.env, eager_load: Rails.application.config.eager_load,
          concurrency: 1, transport: 'in-process Rails integration session; no network server',
          gems: Gem.loaded_specs.transform_values { |s| s.version.to_s }}
if ARGV.first == 'benchmark'
  # Anonymous requests include routing, middleware, ORM, helpers, ERB and body lifetime.
  client = ActionDispatch::Integration::Session.new(Rails.application)
  client.host! 'www.example.com'
  200.times do |i|
    client.get(i.even? ? '/products' : "/products/#{products.first.id}")
    raise 'warmup failed' unless client.response.status == 200
  end
  result[:warmup_requests] = 200
  GC.start
  result[:before] = memory
  timings = []
  count = 1_000
  allocated_before = GC.stat(:total_allocated_objects)
  gc_before = GC.stat
  cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  wall = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  count.times do |i|
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    client.get(i.even? ? '/products' : "/products/#{products.first.id}")
    raise 'request failed' unless client.response.status == 200
    timings << Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
  end
  result[:wall_seconds] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - wall
  result[:cpu_seconds] = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
  result[:allocated_objects] = GC.stat(:total_allocated_objects) - allocated_before
  result[:gc_count] = GC.stat(:count) - gc_before[:count]
  result[:gc_time_ms] = GC.stat(:time) - gc_before[:time]
  result[:requests] = count
  result[:workload] = 'alternating anonymous index (100 rows) and detail, 500 each'
  result[:after_burst] = memory
  GC.start
  result[:after_gc] = memory
  result[:yjit_code] = RubyVM::YJIT.runtime_stats&.slice(:inline_code_size, :outlined_code_size, :code_region_size, :yjit_alloc_size)
  sorted = timings.sort
  result[:latency_ms] = {p50: sorted[(count * 0.5).ceil - 1] * 1000,
                         p95: sorted[(count * 0.95).ceil - 1] * 1000,
                         p99: sorted[(count * 0.99).ceil - 1] * 1000}
  # Instrument separately: inclusive SQL/view spans overlap and are not CPU shares.
  spans = Hash.new { |h, k| h[k] = {count: 0, milliseconds: 0.0} }
  subscriptions = %w[sql.active_record render_template.action_view render_partial.action_view].map do |name|
    ActiveSupport::Notifications.subscribe(name) do |event|
      spans[name][:count] += 1
      spans[name][:milliseconds] += event.duration
    end
  end
  100.times { |i| client.get(i.even? ? '/products' : "/products/#{products.first.id}") }
  subscriptions.each { |s| ActiveSupport::Notifications.unsubscribe(s) }
  result[:instrumented_100_requests] = spans
end
if ARGV.first == 'profile'
  client = ActionDispatch::Integration::Session.new(Rails.application)
  client.host! 'www.example.com'
  request = ->(i) do
    client.get(i.even? ? '/products' : "/products/#{products.first.id}")
    raise 'profile request failed' unless client.response.status == 200
  end
  100.times(&request)
  result[:profiles] = {}
  {cpu: [1_000, 3_000], object: [100, 300]}.each do |mode, (interval, count)|
    GC.start
    data = StackProf.run(mode: mode, interval: interval) { count.times(&request) }
    frames = data[:frames].map { |id, frame| frame.merge(id: id) }
    result[:profiles][mode] = {interval: interval, requests: count, samples: data[:samples],
                               missed_samples: data[:missed_samples], gc_samples: data[:gc_samples],
                               frames: frames}
  end
  counts = Hash.new(0)
  trace = TracePoint.new(:call) do |event|
    if event.path.start_with?(Rails.root.join('app').to_s)
      counts[[event.path.delete_prefix(Rails.root.to_s + '/'), event.method_id.to_s].join(':')] += 1
    end
  end
  trace.enable { 100.times(&request) }
  result[:traced_100_requests] = counts
  result[:profiler] = 'stackprof 0.2.28; diagnostic gem outside unchanged application lockfile'
end
puts JSON.generate(result)
