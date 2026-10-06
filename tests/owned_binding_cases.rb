# frozen_string_literal: true
class OwnedRuntimeFixture
  def binding_dead(value, hook)
    shared = value + value
    synchronous(nil) { |item| shared }
    hook.call(nil)
    'done'
  end
  def binding_rescue(value, hook)
    shared = value + value
    synchronous(nil) { |item| shared }
    begin
      hook.call(nil)
      raise RuntimeError
    rescue RuntimeError
      shared
    ensure
      hook.call(nil)
    end
  end
  def binding_escaped(value, hook)
    shared = value + value
    callback = -> { shared }
    hook.call(nil)
    callback
  end
  def binding_reassign(value, hook)
    shared = value + value
    synchronous(nil) { |item| shared }
    hook.call(nil)
    shared = nil
    synchronous(nil) { |item| shared }
    hook.call(nil)
    shared
  end
  def binding_invoke(callback)
    callback.call
  end
end
