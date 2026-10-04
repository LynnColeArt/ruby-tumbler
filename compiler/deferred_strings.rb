# frozen_string_literal: true

module Tumbler
  # A bounded pure region. Local bindings hold immutable compiler plans, never
  # Ruby descriptor objects. All possible constructions (including dead ones)
  # contribute guards before any allocation or user effect can occur.
  class DeferredStrings
    class Ineligible < StandardError; end
    MAX_PARTS = 16
    MAX_ATOMS = 64
    MAX_CONSTRUCTIONS = 64
    MAX_STATEMENTS = 64
    Plan = Struct.new(:id, :pieces, :fresh, keyword_init: true)
    attr_reader :parts, :kind

    def initialize(method)
      @method = method
      @kind = "deferred"
      @consumer = "string"
      @atoms, @atom_indices, @constructions, @bindings = [], {}, [], []
      @environment, @versions = {}, {}
      @uses_plus = false
      @serial = 0
      body = method[:body]
      return unless body[:op] == "sequence" && (1..MAX_STATEMENTS).cover?(body[:body].length)
      terminal = body[:body].last
      terminal = terminal[:body].first while terminal[:op] == "sequence" && terminal[:body].length == 1
      @consumer = "bytesize" if terminal[:op] == "bytesize"
      return unless @consumer == "bytesize" || body[:body].any? { |node| node[:op] == "write" }

      begin
        method[:parameters].each_with_index do |name, index|
          @environment[name] = Plan.new(id: "arg#{index}", pieces: [atom("argv[#{index}]")], fresh: false)
          @versions[name] = 0
        end
        result = nil
        body[:body].each_with_index do |node, index|
          if @consumer == "bytesize" && index == body[:body].length - 1
            result = value(terminal[:receiver])
          elsif node[:op] == "write"
            result = value(node[:value])
            name = node[:name]
            @environment[name] = result
            @versions[name] = @versions.fetch(name, -1) + 1
            @bindings << { name: name, version: @versions[name], value: result.id, line: node[:line] }
          else
            result = value(node)
          end
        end
        # A borrowed parameter/frozen literal must retain its actual identity.
        # A bytesize consumer can eliminate even a single fresh construction.
        minimum = @consumer == "bytesize" ? 1 : 2
        return unless result.fresh && @constructions.length >= minimum
        @result = result
        @parts = result.pieces
        prune_atoms
      rescue Ineligible
        @parts = nil
      end
    end

    def atom(expression)
      return @atom_indices[expression] if @atom_indices.key?(expression)
      raise Ineligible if @atoms.length == MAX_ATOMS
      index = @atoms.length
      @atoms << expression
      @atom_indices[expression] = index
    end

    def construct(op, pieces, line, reserve = 0)
      raise Ineligible if pieces.length > MAX_PARTS || @constructions.length == MAX_CONSTRUCTIONS
      @serial += 1
      plan = Plan.new(id: "v#{@serial}", pieces: pieces.freeze, fresh: true)
      @constructions << { id: plan.id, op: op, pieces: plan.pieces, reserve: reserve, line: line }
      plan
    end

    def combine(plans)
      raise Ineligible if plans.sum { |plan| plan.pieces.length } > MAX_PARTS
      plans.flat_map(&:pieces)
    end

    def value(node)
      case node[:op]
      when "read"
        @environment.fetch(node[:name]) { raise Ineligible }
      when "string"
        pieces = [atom("literal_values[#{node[:literal]}]")]
        if node[:mutable]
          construct("literal", pieces, node[:line])
        else
          Plan.new(id: "literal#{node[:literal]}", pieces: pieces.freeze, fresh: false)
        end
      when "sequence"
        # Parenthesized reads are fine. Nested sequences with effects are not.
        raise Ineligible unless node[:body].length == 1
        value(node[:body].first)
      when "stringify"
        # The runtime proves exact String inputs; Ruby bypasses String#to_s.
        value(node[:value])
      when "interpolate"
        pieces = combine(node[:parts].map { |part| value(part) })
        construct("interpolate", pieces, node[:line], 1)
      when "send"
        raise Ineligible unless node[:operator] == "+"
        left = value(node[:receiver])
        right = value(node[:argument])
        @uses_plus = true
        construct("plus", combine([left, right]), node[:line])
      else
        # Branches, loops, non-String operands, nested writes, and arbitrary
        # sends require richer effects/continuation analysis.
        raise Ineligible
      end
    end

    def eligible?
      !@parts.nil?
    end

    def prune_atoms
      # Raw local reads/aliases cannot raise or invoke Ruby. Inputs used only
      # there need no String guard. Every actual construction remains checked.
      remap = prune_atom_table(@parts)
      @parts = @parts.map { |index| remap.fetch(index) }.freeze
      @result = Plan.new(id: @result.id, pieces: @parts, fresh: true)
    end

    def prune_atom_table(extra_pieces)
      used = (@constructions.flat_map { |node| node[:pieces] } + extra_pieces).uniq.sort
      remap = used.each_with_index.to_h
      @atoms = used.map { |index| @atoms[index] }
      @constructions = @constructions.map do |node|
        node.merge(pieces: node[:pieces].map { |index| remap.fetch(index) }.freeze)
      end
      remap
    end

    def report
      return nil unless eligible?
      { name: @method[:name], atoms: @atoms, bindings: @bindings,
        consumer: @consumer,
        constructions: @constructions, return_value: @result.id,
        output_pieces: @parts, uses_plus: @uses_plus }
    end

    def literal_indices
      return Array.new(@atoms.length, -1) if ENV['TUMBLER_DISABLE_LITERAL_CACHE'] == '1'
      @atoms.map do |expression|
        match = /\Aliteral_values\[(\d+)\]\z/.match(expression)
        match ? match[1].to_i : -1
      end
    end

    def entry(argv: 'argv', success: '')
      return "" unless eligible?
      checks = @constructions.map do |construction|
        "{#{construction[:pieces].length}, #{construction[:reserve]}, {#{construction[:pieces].join(', ')}}}"
      end.join(",\n")
      <<~C
        VALUE deferred_atoms[] = {#{@atoms.map { |expression| expression.sub(/\Aargv\[/, "#{argv}[") }.join(', ')}};
        static const struct tumbler_string_check deferred_checks[] = {#{checks}};
        static const unsigned char deferred_output[] = {#{@parts.join(', ')}};
        static const int deferred_literals[] = {#{literal_indices.join(', ')}};
        VALUE materialized = tumbler_materialize_strings(#{@atoms.length}, deferred_atoms,
          #{@constructions.length}, deferred_checks, #{@parts.length}, deferred_output,
          deferred_literals, #{@uses_plus ? 1 : 0}, #{@consumer == 'bytesize' ? 1 : 0});
        if (materialized != Qundef) { #{success} return materialized; }
      C
    end
  end
end
