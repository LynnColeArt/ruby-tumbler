# frozen_string_literal: true
# The harness merges these methods into the unchanged streaming fixture's class
# before compiling. CRuby and Tumbler read exactly the same assembled source.
class OwnedRuntimeFixture
  def native_protected(value, hook, fail)
    events = []
    result = synchronous(value) do |item|
      begin
        events << item
        hook.call(item) if hook
        raise ArgumentError if fail
        item
      rescue RuntimeError
        events << 'rescued'
        'rescued'
      ensure
        events << 'ensured'
      end
    end
    [result, events]
  end
  def native_cleanup(value, inner, outer)
    events = []
    begin
      synchronous(value) do |item|
        begin
          events << item
          raise RuntimeError if inner
        ensure
          events << 'inner'
          raise ArgumentError if outer
        end
      end
    rescue ArgumentError
      events << 'argument'
    rescue RuntimeError
      events << 'runtime'
    ensure
      events << 'outer'
    end
    events
  end
end
