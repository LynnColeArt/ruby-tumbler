# frozen_string_literal: true
# Diagnostic call census over original upstream tests, never a timing run.
require 'json'
start = GC.stat
ruby_calls = Hash.new(0)
c_calls = Hash.new(0)
trace = TracePoint.new(:call, :c_call) do |event|
  next unless event.path
  path = File.expand_path(event.path)
  root = ['/tmp/app/', '/opt/corpus-source/'].find { |prefix| path.start_with?(prefix + 'lib/', prefix + 'app/') }
  next unless root
  key = [path.delete_prefix(root), event.lineno,
         event.defined_class.to_s, event.method_id.to_s, event.callee_id.to_s]
  (event.event == :call ? ruby_calls : c_calls)[key] += 1
end
trace.enable
at_exit do
  trace.disable
  finish = GC.stat
  rows = lambda do |counts|
    counts.sort_by { |key, count| [-count, key.map(&:to_s)] }.map do |key, count|
      {path: key[0], line: key[1], owner: key[2], method: key[3], callee: key[4], calls: count}
    end
  end
  report = {ruby: RUBY_DESCRIPTION, pid: Process.pid, ruby_calls: rows.call(ruby_calls), c_calls: rows.call(c_calls),
            total_ruby_calls: ruby_calls.values.sum, total_c_calls: c_calls.values.sum,
            process_allocated_objects: finish[:total_allocated_objects] - start[:total_allocated_objects],
            process_collections: finish[:count] - start[:count],
            scope: 'TracePoint diagnostic over test initialization and original upstream suite; includes profiler overhead. Ruby :call locations identify entered method definitions in production source; C :c_call locations identify production call sites. Counts are not CPU attribution; process allocations/GC include dependencies, harness, and profiler. No timing or speedup claim.'}
  File.write("/tmp/corpus-profile-#{Process.pid}.json", JSON.pretty_generate(report) + "\n")
end
