# frozen_string_literal: true
module ConstantFixtureScope
  OUTER = Object.new
  module Path
    PUBLIC = Object.new
    PRIVATE = Object.new
    private_constant :PRIVATE
  end
  class Parent
    INHERITED = Object.new
  end
  class Child < Parent
    LOCAL = Object.new
    PRIVATE = Object.new
    private_constant :PRIVATE
    def literal
      "stable"
    end
    def own
      LOCAL
    end
    def inherited
      INHERITED
    end
    def outer
      OUTER
    end
    def qualified
      Path::PUBLIC
    end
    def rooted
      ::ConstantFixtureScope::OUTER
    end
    def private_local
      PRIVATE
    end
    def private_path
      Path::PRIVATE
    end
    def unknown
      UNKNOWN
    end
    def repeated
      [LOCAL, LOCAL]
    end
    def dynamic(receiver)
      receiver::PUBLIC
    end
    def literal_self
      self::LOCAL
    end
    def namespace_call
      namespace()::PUBLIC
    end
  end
end
