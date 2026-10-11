# Run inside the pinned container: client and server share isolated loopback.
require 'socket'
require 'json'
require 'digest'
require 'tempfile'
require 'timeout'
require 'time'
BASE = 'build/owned-http'
P99_BUDGET_MS = 1.0

def launch(mode, count, warm: 0, stress: 0, sanitized: false)
  args = if mode.start_with?('ruby-')
    ['ruby', *(mode == 'ruby-yjit' ? ['--yjit'] : []), 'tests/owned_http_reference.rb', mode, warm.to_s, count.to_s, stress.to_s]
  else
    [BASE + (sanitized ? '-sanitized' : '') + '/server', mode.delete_suffix('-packed'), warm.to_s, count.to_s, stress.to_s]
  end
  output, writer = IO.pipe
  error = Tempfile.new('http-errors')
  pid = Process.spawn({'TUMBLER_INLINE_STRINGS'=>(mode.end_with?('-packed') ? '1' : '0'), 'ASAN_OPTIONS'=>'detect_leaks=1:abort_on_error=1', 'UBSAN_OPTIONS'=>'halt_on_error=1:print_stacktrace=1'}, *args, out: writer, err: error)
  writer.close
  line = Timeout.timeout(10) { output.gets }
  raise "server startup: #{error.read}" unless line
  [{pid: pid, output: output, error: error}, JSON.parse(line).fetch('port')]
end

def finish(proc, expected: 0)
  out = Timeout.timeout(15) { proc[:output].read }
  _, status = Process.wait2(proc[:pid]);proc[:waited] = true
  proc[:error].rewind;error = proc[:error].read
  raise [status.exitstatus, out, error].inspect unless status.exitstatus == expected && error.empty?
  row = JSON.parse(out)
  raise row.inspect if row.key?('depth') && (row['depth'] != 0 || !row['roots_restored'])
  row
end

def cleanup(proc)
  unless proc[:waited]
    begin Process.kill('KILL', proc[:pid]); rescue Errno::ESRCH; end
    begin Process.wait(proc[:pid]); rescue Errno::ECHILD; end
  end
  proc[:output].close;proc[:error].close!
end

def request(method, path, body = ''.b, fields = {})
  headers = {'Host'=>'localhost', **fields}
  headers['Content-Length'] ||= body.bytesize.to_s unless body.empty?
  "#{method} #{path} HTTP/1.1\r\n".b + headers.map { |k,v| "#{k}: #{v}\r\n".b }.join + "\r\n".b + body
end

def wire(port, data, fragment: false, reset: false, stall: false)
  socket = TCPSocket.new('127.0.0.1', port)
  socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 1024) if stall
  if fragment
    boundary = [data.bytesize,129].min
    (0...boundary).step(3) { |i| socket.write(data.byteslice(i, [3,boundary-i].min)) }
    socket.write(data.byteslice(boundary..))
  else
    socket.write(data)
  end
  if reset
    socket.readpartial(200)
    socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1,0].pack('ii'))
    return ''.b
  end
  sleep(2.3) if stall
  output = ''.b
  Timeout.timeout(8) do
    begin
      loop { output << socket.readpartial(65536) }
    rescue EOFError, Errno::ECONNRESET
    end
  end
  output
ensure
  socket&.close
end

def decode(raw, head: false)
  header, body = raw.split("\r\n\r\n".b,2)
  raise raw.inspect unless body
  lines = header.split("\r\n".b);status = Integer(lines.shift.split[1])
  headers = lines.map { |line| line.split(': '.b,2) };dict = headers.to_h
  complete = true
  if head || [204,205,304].include?(status)
    raise body.inspect unless body.empty?
    return [status, headers, ''.b, true]
  end
  if dict['transfer-encoding'] == 'chunked'
    rest = body;body = ''.b;complete = false
    while rest.include?("\r\n".b)
      size, rest = rest.split("\r\n".b,2);n = Integer(size,16)
      if n.zero?
        complete = rest == "\r\n".b
        break
      end
      break if rest.bytesize < n+2
      raise 'chunk boundary' unless rest.byteslice(n,2) == "\r\n".b
      body << rest.byteslice(0,n);rest = rest.byteslice(n+2..)
    end
  elsif dict.key?('content-length')
    complete = body.bytesize == Integer(dict['content-length'])
  end
  [status,headers,body,complete]
end

def scenarios
  [
    ['GET','/small','',{},200,'hello',true,1,1],
    ['HEAD','/small','',{},200,'',true,1,0],
    ['GET','/stream','',{},200,"abc\x00\xffend".b,true,1,1],
    ['POST','/echo',"\x00\xffhello\r\n".b,{},200,"\x00\xffhello\r\n".b,true,0,0],
    ['POST','/echo',(0..255).to_a.pack('C*')*4096,{},200,(0..255).to_a.pack('C*')*4096,true,0,0],
    ['POST','/io',"abc\nd\n",{},200,"7:ab:c\n:d\n:abc\nd\n",true,0,0],
    ['POST','/env?x=1&y=2','abc',{'X-Sample'=>'works','Content-Type'=>'text/plain'},200,'POST:x=1&y=2:works:text/plain:3',true,0,0],
    ['GET','/empty','',{},204,'',true,1,0],
    ['GET','/reset','',{},205,'',true,1,0],
    ['GET','/cached','',{},304,'',true,1,0],
    ['GET','/cookies','',{},200,'ok',true,0,0],
    ['GET','/fail','',{},200,'first',false,1,1],
    ['GET','/close-fail','',{},200,'first',false,1,1],
    ['GET','/invalid-chunk','',{},200,'first',false,1,1],
    ['GET','/bad-header','',{},500,'',true,1,0],
    ['GET','/header-injection','',{},500,'',true,1,0],
    ['GET','/short','',{},200,'short',false,1,1],
    ['GET','/long','',{},200,'',false,1,1],
    ['GET','/raise','',{},500,'',true,0,0],
    ['GET','/retain','',{},200,'saved',true,1,1],
    ['GET','/invoke','',{},200,'inactive',true,0,0],
    ['GET','/large','',{},200,'0123456789abcdef'*512,true,1,1],
    ['GET','/missing','',{},404,'missing',true,0,0]
  ]
end

def app_cases(mode, stress: 0, sanitized: false, sockets: false)
  proc,port = launch(mode, scenarios.length*2+(sockets ? 4 : 0), stress: stress, sanitized: sanitized)
  closed = each = 0;rows = []
  scenarios.each_with_index do |(method,path,body,fields,status,expected,complete,c,e),index|
    raw = wire(port,request(method,path,body.b,fields),fragment: index%3==0)
    row = decode(raw,head: method=='HEAD')
    raise [mode,stress,path,row[0],row[2].byteslice(0,100),row[3]].inspect unless [row[0],row[2],row[3]] == [status,expected.b,complete]
    raise row.inspect if path=='/cookies' && row[1].select { |k,v| k=='set-cookie' }.map(&:last) != ['a=1','b=2']
    date=row[1].to_h.fetch('date');raise date unless (Time.now-Time.httpdate(date)).abs<10
    rows << Digest::SHA256.hexdigest(raw.sub(/^date: [^\r]*\r\n/,''));closed+=c;each+=e
    state = decode(wire(port,request('GET','/state')))
    raise [mode,path,state].inspect unless state[2] == "#{closed}:#{each}"
  end
  if sockets
    wire(port,request('GET','/backpressure'),reset: true);closed+=1;each+=1
    raise 'reset close' unless decode(wire(port,request('GET','/state')))[2] == "#{closed}:#{each}"
    blocked = TCPSocket.new('127.0.0.1',port)
    begin
      blocked.setsockopt(Socket::SOL_SOCKET,Socket::SO_RCVBUF,1024)
      blocked.write(request('GET','/backpressure'))
      started = clock
      state = decode(wire(port,request('GET','/state')))
      waited = clock-started
      closed+=1;each+=1
      raise ['timeout close',waited,state].inspect unless state[2] == "#{closed}:#{each}" && waited>=1.5 && waited<7
      raise 'timeout headers' unless blocked.readpartial(200).start_with?('HTTP/1.1 200 ')
    ensure
      blocked.close
    end
  end
  [rows,finish(proc)]
ensure
  cleanup(proc) if proc
end

def malformed
  [
    ["GET / HTTP/1.1\r\n\r\n",400],
    ["CONNECT x:80 HTTP/1.1\r\nHost: x\r\n\r\n",501],
    ["GET / HTTP/1.0\r\nHost: x\r\n\r\n",505],
    ["GET / HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx",400],
    ["GET / HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\nx",400],
    ["GET / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",501],
    ["GET / HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\n\r\n",417],
    ["GET / HTTP/1.1\r\nHost: x\r\nContent-Length: -1\r\n\r\n",400],
    ["GET / HTTP/1.1\r\nHost: x\r\nContent-Length: 1048577\r\n\r\n",413],
    ["GET / HTTP/1.1\r\nHost: x\r\nContent-Length: 999999999999999999999999\r\n\r\n",400],
    ["GET / HTTP/1.1\r\nHost: x:abc\r\n\r\n",400],
    ["GET / HTTP/1.1\r\nHost: x\r\nX_Foo: ambiguous\r\n\r\n",400],
    ["GET / HTTP/1.1\r\nHost : x\r\n\r\n",400],
    ["GET / HTTP/1.1\r\nHost: x\r\n folded: x\r\n\r\n",400],
    ["GET /#frag HTTP/1.1\r\nHost: x\r\n\r\n",400],
    ["GET http://x/ HTTP/1.1\r\nHost: x\r\n\r\n",400],
    ["GET / HTTP/1.1\r\nHost: x\r\nX: a\x00b\r\n\r\n",400],
    ["GET / HTTP/1.1\r\nHost: x\r\nX: #{'a'*8200}\r\n\r\n",431]
  ]
end

def cancellation(sanitized, mode)
  [false,true].map do |active|
    proc,port = launch(mode,1,sanitized: sanitized)
    begin
      if active
        socket = TCPSocket.new('127.0.0.1',port);socket.write(request('GET','/backpressure'));socket.readpartial(200)
      end
      Process.kill(active ? 'INT' : 'TERM', proc[:pid])
      stats = finish(proc,expected: active ? 0 : 1)
      raise stats.inspect if active && stats['errors'] != 1
      {mode: mode,active_response: active,sanitized: sanitized,stats: stats}
    ensure
      socket&.close;cleanup(proc)
    end
  end
end

def verify
  probes = ['','-sanitized'].product(['0','1']).map do |suffix,packed|
    out = IO.popen({'TUMBLER_INLINE_STRINGS'=>packed,'ASAN_OPTIONS'=>'detect_leaks=1:abort_on_error=1','UBSAN_OPTIONS'=>'halt_on_error=1'},[BASE+suffix+'/io-probe'], &:read)
    raise out unless $?.success?
    row=JSON.parse(out)
    raise ['stale IO probe',row].inspect unless %w[io_and_budget_probe key_cache_probe vector_boundary_probe optimized_budget_probe stress].all? { |key| row[key] }
    row.merge('inline_strings'=>Integer(packed),'sanitized'=>!suffix.empty?)
  end
  lint = IO.popen(['ruby','tests/owned_http_lint.rb'], &:read);raise lint unless $?.success?
  controls=[];reference=nil
  ['ruby-off','ruby-yjit'].each do |mode|
    rows,stats = app_cases(mode)
    raise mode if reference && rows != reference
    reference ||= rows;controls << {mode: mode,stats: stats}
  end
  [false,true].each do |sanitized|
    [['heap',0],['borrow',0],['borrow-fast',0],['borrow-fast',1],['borrow-keys',0],['borrow-keys',1],['borrow-vectors',0],['borrow-keys-vectors',0],['borrow-keys-vectors',1],['borrow-vectors-packed',0],['borrow-vectors-packed',1],['borrow-keys-vectors-packed',0],['borrow-keys-vectors-packed',1]].each do |mode,stress|
      rows,stats = app_cases(mode,stress: stress,sanitized: sanitized,sockets: true)
      raise [mode,stress,sanitized].inspect unless rows == reference
      proc,port = launch(mode,malformed.length,stress: stress,sanitized: sanitized)
      begin
        malformed.each { |data,status| raise [data,status].inspect unless decode(wire(port,data))[0] == status }
        bad = finish(proc);raise bad.inspect unless bad['errors']==malformed.length
      ensure
        cleanup(proc)
      end
      controls << {mode: mode,stress: stress,sanitized: sanitized,stats: stats,malformed_cases: malformed.length}
    end
  end
  {app_cases: scenarios.length,controls: controls,io_probes: probes,rack_lint: JSON.parse(lint),cancellation: [false,true].flat_map { |s| ['borrow-fast','borrow-keys-vectors','borrow-keys-vectors-packed'].flat_map { |m| cancellation(s,m) } },raw_wire_sha256: Digest::SHA256.hexdigest(JSON.generate(reference))}
end

def clock
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

def median(values)
  values=values.sort;n=values.length;n.odd? ? values[n/2] : (values[n/2-1]+values[n/2])/2.0
end

def benchmark(repeat,requests)
  modes=['borrow-vectors','borrow-vectors-packed','borrow-keys-vectors','borrow-keys-vectors-packed','ruby-off','ruby-yjit'];samples=[];warm=1000
  [['small','hello'],['large','0123456789abcdef'*512]].each do |workload,body|
    repeat.times do |repetition|
      modes.rotate(repetition).each do |mode|
        proc,port=launch(mode,requests,warm: warm);raw=request('GET','/'+workload);latencies=[];start=nil;wire_octets=0
        begin
          (warm+requests).times do |i|
            start=clock if i==warm
            t=clock;got=wire(port,raw);elapsed=clock-t
            decoded=decode(got);raise mode unless decoded[0]==200 && decoded[2]==body && decoded[3]
            if i>=warm
              latencies << elapsed*1000;wire_octets+=got.bytesize
            end
          end
          wall=clock-start;stats=finish(proc);raise stats.inspect unless stats['errors']==0
          unless mode.start_with?('ruby-')
            minimum=workload=='small' ? 2 : mode.include?('vectors') ? 4 : 8
            raise ['layout control',mode,stats].inspect unless stats['inline_strings']==(mode.end_with?('-packed') ? 1 : 0)
            raise ['wire counters',stats,wire_octets].inspect unless stats['send_octets']==wire_octets && stats['send_calls']>=minimum*requests
          end
          latencies.sort!
          stats.merge!('mode'=>mode,'workload'=>workload,'repetition'=>repetition,'wall_seconds'=>wall,'requests_per_second'=>requests/wall,
                       'latency_ms'=>{'p50'=>latencies[((latencies.length-1)*0.5).to_i], 'p95'=>latencies[((latencies.length-1)*0.95).to_i], 'p99'=>latencies[((latencies.length-1)*0.99).to_i]})
          raise ['p99 budget exceeded',stats].inspect if stats['latency_ms']['p99']>P99_BUDGET_MS
          samples << stats
        ensure
          cleanup(proc)
        end
      end
    end
  end
  medians=['small','large'].to_h do |workload|
    [workload,modes.to_h do |mode|
      rows=samples.select { |r| r['mode']==mode && r['workload']==workload }
      [mode,%w[cpu_seconds max_rss_kib allocations collections requests_per_second].to_h { |key| [key,median(rows.map { |r| r[key] })] }]
    end]
  end
  {concurrency: 1,p99_budget_ms: P99_BUDGET_MS,client_response_timeout_seconds: 8,connections: 'close after every response',warmup_requests: warm,timed_requests: requests,repeat: repeat,samples: samples,medians: medians}
end
if $PROGRAM_NAME==__FILE__
  action=ARGV.shift;repeat=6;requests=12000
  until ARGV.empty?
    key=ARGV.shift;value=Integer(ARGV.shift);key=='--repeat' ? repeat=value : requests=value
  end
  puts JSON.generate(action=='verify' ? verify : benchmark(repeat,requests))
end
