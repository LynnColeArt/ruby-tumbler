# frozen_string_literal: true
module PredicateFixture
  class Target; end
  module Helpers
    private
    def rejected(args)
      args.reject { |arg| arg.is_a?(Target) }
    end
    def selected(args)
      args.select { |arg| arg.is_a?(Target) }
    end
    def detected(args)
      args.detect { |arg| arg.is_a?(Target) }
    end
    def captured(args, target)
      args.select { |arg| arg.is_a?(target) }
    end
    def effectful(args)
      args.select { |arg| record(arg); arg.is_a?(Target) }
    end
    def nonlocal(args)
      args.select { |arg| return arg }
    end
    def forwarded(args, &block)
      args.select(&block)
    end
    def partial(args)
      result = args.reject { |arg| arg.is_a?(Target) }
      result
    end
  end
  class Host
    include Helpers
  end
end
