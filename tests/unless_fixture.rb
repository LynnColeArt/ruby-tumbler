# frozen_string_literal: true
class UnlessBangTrap
  def !
    raise RuntimeError
  end
end

class UnlessHarness
  def initialize
    @checks = 0
    @branch = 0
  end

  def trap
    UnlessBangTrap.new
  end

  def choose(value)
    unless value
      11
    else
      22
    end
  end

  def modifier(value)
    result = 7
    result = 9 unless value
    result
  end

  def empty(value)
    unless value
      3
    end
  end

  def identity_unless(value)
    unless value
      value
    else
      value
    end
  end

  def checked(value)
    @checks = @checks + 1
    value
  end

  def checked_twice(value)
    @checks = @checks + 2
    value
  end

  def effect(value)
    @checks = 0
    @branch = 0
    result = unless checked(value)
      @branch = @branch + 1
      11
    else
      @branch = @branch + 100
      22
    end
    [result, @checks, @branch]
  end

  def nested(left, right)
    unless left
      unless right
        1
      else
        2
      end
    else
      3
    end
  end

  def cleanup(value)
    @checks = 0
    result = 0
    begin
      unless checked(value)
        raise RuntimeError
      else
        result = 12
      end
    rescue RuntimeError
      result = 44
    ensure
      @checks = @checks + 10
    end
    [result, @checks]
  end

  def block(value)
    result = 0
    [1, 2].each { |n| result = result + n unless value }
    result
  end

  def retain(value)
    -> { unless value; 1; else; 2; end }
  end

  def invoke(handle)
    handle.call
  end
end
