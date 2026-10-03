# frozen_string_literal: true

module TumblerRack
  class Body
    attr_reader :close_calls

    def initialize(chunks, log = nil)
      @chunks, @log, @close_calls = chunks, log, 0
    end

    def each
      raise 'body already closed' if @close_calls > 0
      @chunks.each { |chunk| yield chunk }
    end

    def close
      @close_calls += 1
      @log << :closed if @log
      @chunks = nil
    end
  end

  # Ruby owns routing and body lifetime. The graph variant also compiles
  # response headers and arrays; this is a bounded integration fixture.
  class App
    def initialize(kernels, manual: false, calls: false, graph: false)
      @kernels, @manual, @calls, @graph = kernels, manual, calls, graph
    end

    def call(env)
      head = env.fetch('REQUEST_METHOD') == 'HEAD'
      return error(404, 'Not found', head, env) unless env.fetch('PATH_INFO') == '/page'
      unless %w[GET HEAD].include?(env.fetch('REQUEST_METHOD'))
        return error(405, 'Method not allowed', false, env, 'allow' => 'GET, HEAD')
      end
      title = env.fetch('tumbler.title_html')
      text = env.fetch('tumbler.text_html')
      if @manual
        # Algorithm control for exact plain Strings only, not a general rewrite.
        page = head ? nil : "<h1>#{title}</h1><p>#{text}</p>"
        length = head ? title.bytesize + text.bytesize + 16 : page.bytesize
        budget = length * 2
        cost = budget > 4096 ? budget + 128 : budget + 32
      elsif @graph
        response = head ? @kernels.response_rack_head(title, text) : @kernels.response_rack_get(title, text)
        response[2] = Body.new(response[2], env['tumbler.close_log'])
        return response
      elsif @calls
        page, length, cost = head ? @kernels.response_head(title, text) : @kernels.response_get(title, text)
      else
        cost = @kernels.response_cost(title, text)
        if head
          length = @kernels.response_length(title, text)
          page = nil
        else
          page = @kernels.response_page(title, text)
          length = page.bytesize
        end
      end
      headers = { 'content-type' => 'text/html; charset=utf-8',
                  'content-length' => length.to_s, 'x-render-cost' => cost.to_s }
      [200, headers, Body.new(page ? [page] : [], env['tumbler.close_log'])]
    end

    def error(status, text, head, env, extra = {})
      headers = { 'content-type' => 'text/plain', 'content-length' => text.bytesize.to_s }.merge(extra)
      [status, headers, Body.new(head ? [] : [text], env['tumbler.close_log'])]
    end
  end

  def self.original_kernels(calls: false)
    source = File.expand_path('request_kernels.rb', __dir__)
    text = File.read(source)
    text += "\n" + File.read(File.expand_path('request_calls.rb', __dir__)) if calls
    Object.new.extend(Module.new { module_eval(text, source) })
  end
end
