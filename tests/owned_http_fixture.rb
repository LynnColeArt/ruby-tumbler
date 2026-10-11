# frozen_string_literal: true
class HttpBody
  def initialize(chunks, state, failure)
    @chunks = chunks
    @state = state
    @failure = failure
    @closed = false
  end
  def emit(chunks)
    i = 0
    count = @failure == 4 ? 4096 : chunks.length
    while i < count
      if @failure == 1 && i == 1
        raise 'producer failure'
      end
      yield(@failure == 4 ? chunks[0] : chunks[i])
      i = i + 1
    end
  end
  def each(&block)
    @state[1] = @state[1] + 1
    if @failure == 3
      @state[2] = block
    end
    self.emit(@chunks) { |part| yield(part) }
  end
  def close
    if @closed
      raise 'double close'
    end
    @closed = true
    @state[0] = @state[0] + 1
    @chunks = nil
    if @failure == 2
      raise ArgumentError
    end
  end
end
class HttpApplication
  def initialize
    @state = [0, 0, nil]
  end
  def io_check(input, errors)
    buffer = 'old' + ''
    first = input.read(2, buffer)
    score = 0
    if first.equal?(buffer)
      score = score + 1
    end
    second = input.gets
    rest = input.read
    if input.read(1) == nil && input.read(0) == '' && input.read == ''
      score = score + 2
    end
    input.rewind
    lines = '' + ''
    input.each { |line| lines << line }
    errors.write('log')
    errors.puts(12)
    errors.flush
    input.close
    begin
      input.read
    rescue IOError
      score = score + 4
    end
    score.to_s + ':' + first + ':' + second + ':' + rest + ':' + lines
  end
  def call(env)
    path = env['PATH_INFO']
    if path == '/state'
      [200, {}, [@state[0].to_s + ':' + @state[1].to_s]]
    elsif path == '/echo'
      [200, {'content-type' => 'application/octet-stream'}, [env['rack.input'].read]]
    elsif path == '/io'
      [200, {}, [self.io_check(env['rack.input'], env['rack.errors'])]]
    elsif path == '/env'
      [200, {}, [env['REQUEST_METHOD'] + ':' + env['QUERY_STRING'] + ':' + env['HTTP_X_SAMPLE'] + ':' + env['CONTENT_TYPE'] + ':' + env['CONTENT_LENGTH']]]
    elsif path == '/invoke'
      begin
        @state[2].call('late')
        [200, {}, ['unsafe']]
      rescue IOError
        [200, {}, ['inactive']]
      ensure
        @state[2] = nil
      end
    elsif path == '/small'
      [200, {'content-type' => 'text/plain', 'content-length' => '5'}, HttpBody.new(['hello'], @state, 0)]
    elsif path == '/stream'
      [200, {'content-type' => 'application/octet-stream'}, HttpBody.new(['', 'abc', "\x00\xff", 'end', ''], @state, 0)]
    elsif path == '/fail'
      [200, {}, HttpBody.new(['first', 'second'], @state, 1)]
    elsif path == '/close-fail'
      [200, {}, HttpBody.new(['first'], @state, 2)]
    elsif path == '/retain'
      [200, {}, HttpBody.new(['saved'], @state, 3)]
    elsif path == '/invalid-chunk'
      [200, {}, HttpBody.new(['first', 123], @state, 0)]
    elsif path == '/bad-header'
      [200, {'X-invalid' => 'x'}, HttpBody.new(['hidden'], @state, 0)]
    elsif path == '/header-injection'
      [200, {'x-invalid' => "x\r\ninjected: yes"}, HttpBody.new(['hidden'], @state, 0)]
    elsif path == '/short'
      [200, {'content-length' => '10'}, HttpBody.new(['short'], @state, 0)]
    elsif path == '/long'
      [200, {'content-length' => '2'}, HttpBody.new(['long'], @state, 0)]
    elsif path == '/empty'
      [204, {}, HttpBody.new(['hidden'], @state, 0)]
    elsif path == '/reset'
      [205, {'content-length' => '0'}, HttpBody.new(['hidden'], @state, 0)]
    elsif path == '/cached'
      [304, {}, HttpBody.new(['hidden'], @state, 0)]
    elsif path == '/cookies'
      [200, {'set-cookie' => ['a=1', 'b=2']}, ['ok']]
    elsif path == '/raise'
      raise 'application failure'
    elsif path == '/backpressure'
      [200, {}, HttpBody.new([self.payload], @state, 4)]
    elsif path == '/large'
      [200, {}, HttpBody.new([self.payload, self.payload], @state, 0)]
    else
      [404, {'content-length' => '7'}, ['missing']]
    end
  end
  def payload
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'
  end
end
