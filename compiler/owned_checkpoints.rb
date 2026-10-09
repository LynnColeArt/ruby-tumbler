# frozen_string_literal: true

module Tumbler
  # Must facts, never profile guesses: omit nonheap values and reuse snapshots
  # only while the corresponding unaddressable native variable is unchanged.
  class OwnedCheckpoints
    IMMEDIATE = %w[RT_INT RT_BOOL RT_LOAD_NIL RT_LOAD_SELF RT_CLASS_VALUE RT_BLOCK_GIVEN RT_BYTESIZE RT_EACH_START].freeze
    EMPTY = -1

    def initialize(bytecode, bindings, normal, exceptions, live, checkpoints, locations)
      @code, @normal, @exceptions = bytecode.code, normal, exceptions
      @locations, @checkpoints = locations, checkpoints
      entry = (0...bytecode.slots).to_a - (0...bytecode.parameter_count).to_a - bindings
      immediate = flow(entry) do |pc, before|
        ins = @code[pc]
        after = before - definitions(ins)
        if IMMEDIATE.include?(ins[:op]) || (ins[:op] == 'RT_MOVE' && before.include?(ins[:a]))
          after |= [ins.fetch(:dst)]
        end
        [after.sort, before & after]
      end
      @active = checkpoints.to_h { |pc| [pc, live[pc] - bindings - (immediate[pc] || [])] }
      initial = bytecode.cell_mask.zero? ? [] : live[0] - bindings - entry
      conflicts = Hash.new { |h, k| h[k] = [] }
      (@active.values + [initial]).each do |slots|
        slots.each { |slot| conflicts[slot] |= slots - [slot] }
      end
      @colors = {}
      conflicts.keys.sort_by { |slot| [-conflicts[slot].length, slot] }.each do |slot|
        used = conflicts[slot].filter_map { |other| @colors[other] }
        @colors[slot] = (0..used.length).find { |color| !used.include?(color) }
      end
      @width = (@colors.values.max || -1) + 1
      @capacity = @width + 1 # lexical block occupies the permanent first root
      unknown = Array.new(@width)
      @initial, entry_cache = snapshot(initial, unknown)
      caches = flow(entry_cache, cache: true) do |pc, before|
        after = @active.key?(pc) ? snapshot(@active[pc], before)[1] : before.dup
        changed = definitions(@code[pc])
        after.map! { |slot| changed.include?(slot) ? nil : slot }
        [after, meet_cache(before, after)]
      end
      @writes, @copies, @clears = {}, 0, 0
      checkpoints.each do |pc|
        text, _, copies, clears = snapshot(@active[pc], caches[pc] || unknown)
        @writes[pc] = text
        @copies += copies; @clears += clears
      end
      @omissions = checkpoints.sum { |pc| (live[pc] - bindings).length - @active[pc].length }
      @reuse = checkpoints.sum { |pc| @active[pc].length } - @copies
    end

    # EACH_NEXT may leave both operands unchanged on the exhausted branch.
    # Invalidating both is conservative for cache and immediate facts.
    def definitions(ins)
      Array(ins[:dst]) + (ins[:op] == 'RT_EACH_NEXT' ? [ins[:b]] : [])
    end

    def meet_cache(a, b)
      a.zip(b).map { |left, right| left == right ? left : nil }
    end

    # nil means unreachable, distinct from the empty/unknown must-fact value.
    # Starting from actual entry facts prevents self-supporting loop proofs.
    def flow(entry, cache: false)
      incoming = Array.new(@code.length)
      incoming[0] = entry
      queue = [0]
      until queue.empty?
        pc = queue.shift
        ordinary, exceptional = yield(pc, incoming[pc])
        [[@normal[pc], ordinary], [@exceptions[pc], exceptional]].each do |targets, facts|
          targets.each do |target|
            prior = incoming[target]
            merged = if prior.nil?
                       facts.dup
                     elsif cache
                       meet_cache(prior, facts)
                     else
                       prior & facts
                     end
            next if prior == merged
            incoming[target] = merged
            queue << target unless queue.include?(target)
          end
        end
      end
      incoming
    end

    def snapshot(active, before)
      expected = active.to_h { |slot| [@colors.fetch(slot), slot] }
      count = (expected.keys.max || -1) + 1
      after = Array.new(@width)
      text = ''; copies = 0; clears = 0
      count.times do |color|
        value = expected.fetch(color, EMPTY)
        if before[color] != value
          text += "roots[#{color+1}]=#{value == EMPTY ? 'RT_NIL' : @locations.fetch(value)};"
          value == EMPTY ? clears += 1 : copies += 1
        end
        after[color] = value
      end
      [text + "frame.count=#{count+1};", after, copies, clears]
    end

    def checkpoint(pc) = @writes.fetch(pc, '')
    def initial = 'roots[0]=block;frame.count=1;' + @initial
    attr_reader :capacity
    def report
      {checkpoint_strategy: 'colored-must-facts', checkpoint_capacity: @capacity,
       checkpoint_value_copies: @copies, checkpoint_nil_clears: @clears,
       checkpoint_immediate_omissions: @omissions, checkpoint_reused_copies: @reuse,
       permanent_block_roots: 1}
    end
  end
end
