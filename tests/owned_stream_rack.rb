# frozen_string_literal: true
require 'json'
require 'rack'
require 'rack/lint'
require 'rack/mock'

class NativeBody
  attr_reader :state
  def initialize(binary, mode, bytes, count, producer_fail, close_fail, invalid: false)
    @pipe = IO.popen([binary, mode, 'stress'], 'r+')
    @pipe.sync = true
    @pipe.puts(invalid ? 'invalid' : "open #{bytes.empty? ? '-' : bytes.unpack1('H*')} #{count} #{producer_fail} #{close_fail ? 1 : 0}")
    @state = JSON.parse(@pipe.readline)
  end
  def each
    @pipe.puts('each')
    pending = nil
    loop do
      event = JSON.parse(@pipe.readline)
      if event['complete']
        @state = event
        break
      end
      begin
        chunk = event['string'] ? [event.fetch('hex')].pack('H*') : 1
        yield chunk
        @pipe.puts('collect')
      rescue Exception => error
        pending = error
        @pipe.puts('fail')
      end
    end
    raise pending if pending
    raise RuntimeError, 'native producer failed' if @state['error'] != 0
  end
  def close
    @pipe.puts('close')
    @state = JSON.parse(@pipe.readline)
    raise ArgumentError, 'native close failed' if @state['error'] != 0
  end
  def finish
    @pipe.puts('quit'); @pipe.close
    raise 'native transport failed' unless $?.success?
  end
end

binary, mode = ARGV
checks = 0
['', 'abc', "λ🍩", "\0\xff".b].each do |bytes|
  [0, 1, 4].each do |count|
    [-1, 0, 1, 4].each do |producer_fail|
      [-1, 0, 1].each do |consumer_fail|
        [false, true].each do |close_fail|
          original = NativeBody.new(binary, mode, bytes, count, producer_fail, close_fail)
          body = Rack::Lint.new(->(_env) { [200, {'content-type'=>'application/octet-stream'}, original] }).call(Rack::MockRequest.env_for('/'))[2]
          received = []; failure = nil
          begin
            begin
              body.each do |chunk|
                raise RuntimeError, 'consumer failed' if received.length == consumer_fail
                received << chunk
              end
            ensure
              body.close
            end
          rescue Exception => error
            failure = error
          end
          expected = count
          expected = [expected, producer_fail].min if producer_fail >= 0
          expected = [expected, consumer_fail].min if consumer_fail >= 0
          raise "partial bytes mismatch #{[bytes, count, producer_fail, consumer_fail, close_fail, received, original.state].inspect}" unless received.join.b == bytes.b * expected
          wanted = close_fail ? ArgumentError : expected < count ? RuntimeError : nil
          raise "wrong failure #{failure.inspect}" unless wanted ? failure.is_a?(wanted) : failure.nil?
          raise 'resource/stack not released' unless original.state.values_at('closed','released','depth','roots') == [1,true,0,false]
          raise 'cleanup missing/repeated' unless original.state['events'].count('each-end')==1 && original.state['events'].count('close')==1
          # Repeating the chosen body's close is idempotent even after a failure.
          original.close
          raise 'duplicate physical close' unless original.state['events'].count('close')==1
          original.finish; checks += 1
        end
      end
    end
  end
end
original = NativeBody.new(binary, mode, 'x', 1, -1, false, invalid: true)
body = Rack::Lint.new(->(_env) { [200, {}, original] }).call(Rack::MockRequest.env_for('/'))[2]
begin
  begin
    body.each { |_chunk| raise 'lint accepted non-string chunk' }
    raise 'expected lint rejection'
  ensure
    body.close
  end
rescue Rack::Lint::LintError
  raise 'invalid body leaked resource' unless original.state['released']
end
original.finish;checks += 1
original = NativeBody.new(binary, mode, 'discard', 2, -1, false)
original.close
raise 'discard enumerated body' unless original.state['events']==['close']
original.finish;checks += 1
puts JSON.generate({rack_lint:'passed', rack_version:Rack.release, cases:checks, mode:mode, transport:'synchronous native chunk delivery; Ruby Rack host'})
