# frozen_string_literal: true

module Tumbler
  # An explicit composition entry for one reviewed Rails producer/consumer pair.
  # Its producer prefix is the ordinary compiler IR, including every callback.
  class TagSink
    SOURCE_SHA256 = '288d9d14a4ad23077d998f80a4ab88f609373b5f73f6d278b750c65170e11b4f'
    OWNER = 'ActionView::Helpers::TagHelper::TagBuilder'
    DESTINATION = '__tumbler_tag_destination'
    CONSUMER = '__tumbler_tag_consumer'
    attr_reader :method, :index

    def initialize(methods, owner, source)
      raise Unsupported, 'tag sink requires the pinned Rails TagBuilder source and sole content_tag_string body' unless
        owner == OWNER && Digest::SHA256.file(source).hexdigest == SOURCE_SHA256 &&
        methods.length == 1 && methods.first[:name] == 'content_tag_string'
      producer = Marshal.load(Marshal.dump(methods.first))
      tail = producer.dig(:body, :body)&.last
      raise Unsupported, 'tag sink requires a terminal interpolation.html_safe' unless
        producer[:parameters].length == 4 && producer[:required] == 3 &&
        tail&.dig(:op) == 'bridge' && tail[:kind] == 'html_safe' &&
        tail[:values].length == 1 && tail[:values][0][:op] == 'interpolate' &&
        !producer[:locals].include?(DESTINATION)
      @index = methods.length
      producer[:name] = '$tag_sink'
      producer[:parameters].concat([DESTINATION, CONSUMER])
      producer[:locals].concat([DESTINATION, CONSUMER])
      tail[:kind] = 'tag_sink_html'
      tail[:destination] = DESTINATION
      tail[:consumer] = CONSUMER
      @method = producer
    end

    def report
      {entry: 'append_tag(output, builder, name, content, options, escape=true)',
       source_sha256: SOURCE_SHA256, producer: 'content_tag_string', consumer: 'OutputBuffer#<<',
       prefix: 'original compiled producer including escaping and conversions, exactly once',
       checkpoint: 'after interpolation conversions, before result materialization or buffer mutation',
       failure: 'materialize the producer result, then call the current public output append',
       entry_failure: 'call the current public producer, then the current public output append',
       scope: 'explicit compiler composition entry; no automatic ERB/link_to rewriting'}
    end
  end
end
