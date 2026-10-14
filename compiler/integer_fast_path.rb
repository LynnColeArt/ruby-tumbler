# frozen_string_literal: true

module Tumbler
  # A pure region: exact immediate Integer inputs, guarded built-in operators,
  # no Ruby calls, allocations, safepoints, or externally visible writes.
  # Bailout can restart the boxed body because no observable operation occurred.
  class IntegerFastPath
    class Ineligible < StandardError; end
    LOOP_BUDGET = 1024
    attr_reader :mask

    def initialize(method, index, parameter_types: nil)
      @method = Marshal.load(Marshal.dump(method))
      @index, @mask = index, 0
      @types = @method[:parameters].zip(parameter_types || Array.new(@method[:parameters].length, :integer)).to_h
      @serial, @lines = 0, []
      begin
        raise Ineligible if @method[:native_signature]
        analyze(@method[:body], @types.dup)
        @eligible = true
      rescue Ineligible
        @eligible = false
      end
    end

    def eligible?
      @eligible
    end

    def analyze(node, environment)
      type = case node[:op]
      when "integer" then :integer
      when "boolean" then :boolean
      when "nil" then :nil
      when "read"
        environment.fetch(node[:name]) { raise Ineligible }
      when "write"
        value = analyze(node[:value], environment)
        name = node[:name]
        raise Ineligible if @types.key?(name) && @types[name] != value
        @types[name] = environment[name] = value
      when "sequence"
        node[:body].map { |child| analyze(child, environment) }.last || :nil
      when "send"
        left = analyze(node[:receiver], environment)
        right = analyze(node[:argument], environment)
        raise Ineligible unless left == :integer && right == :integer
        code = Frontend::OPERATORS.index(node[:operator].to_sym)
        @mask |= 1 << code
        code < 3 ? :integer : :boolean
      when "if"
        analyze(node[:condition], environment)
        yes_env, no_env = environment.dup, environment.dup
        yes = analyze(node[:then], yes_env)
        no = analyze(node[:else], no_env)
        raise Ineligible unless yes == no
        environment.replace(yes_env.select { |name, value| no_env[name] == value })
        yes
      when "while"
        # First predicate may assign locals; later iterations must preserve their types.
        analyze(node[:condition], environment)
        loop_env = environment.dup
        analyze(node[:body], loop_env)
        environment.each { |name, value| raise Ineligible unless loop_env[name] == value }
        :nil
      else
        raise Ineligible
      end
      node[:native_type] = type
    end

    def temp
      @serial += 1
      "%f#{@serial}"
    end

    def label
      @serial += 1
      "fast#{@serial}"
    end

    def emit(line)
      @lines << "  #{line}"
    end

    def block(name)
      @lines << "#{name}:"
    end

    def load(pointer)
      result = temp
      emit "#{result} = load i64, ptr #{pointer}, align 8"
      result
    end

    def store(pointer, value)
      emit "store i64 #{value}, ptr #{pointer}, align 8"
    end

    def truth(node)
      value = expression(node)
      return "true" if node[:native_type] == :integer
      return "false" if node[:native_type] == :nil
      result = temp
      emit "#{result} = icmp ne i64 #{value}, 0"
      result
    end

    def guard(condition)
      next_block = label
      emit "br i1 #{condition}, label %#{next_block}, label %bailout"
      block(next_block)
    end

    def arithmetic(operator, left, right)
      intrinsic = { "+" => "sadd", "-" => "ssub", "*" => "smul" }.fetch(operator)
      pair, result, overflow = temp, temp, temp
      emit "#{pair} = call {i64, i1} @llvm.#{intrinsic}.with.overflow.i64(i64 #{left}, i64 #{right})"
      emit "#{result} = extractvalue {i64, i1} #{pair}, 0"
      emit "#{overflow} = extractvalue {i64, i1} #{pair}, 1"
      no_overflow, lower, upper, within, valid = temp, temp, temp, temp, temp
      emit "#{no_overflow} = xor i1 #{overflow}, true"
      emit "#{lower} = icmp sge i64 #{result}, -4611686018427387904"
      emit "#{upper} = icmp sle i64 #{result}, 4611686018427387903"
      emit "#{within} = and i1 #{lower}, #{upper}"
      emit "#{valid} = and i1 #{within}, #{no_overflow}"
      guard(valid)
      result
    end

    def expression(node)
      case node[:op]
      when "integer" then node[:value].to_s
      when "boolean" then node[:value] ? "1" : "0"
      when "nil" then "0"
      when "read" then load(@locals.fetch(node[:name]))
      when "write"
        value = expression(node[:value])
        store(@locals.fetch(node[:name]), value)
        value
      when "sequence"
        node[:body].map { |child| expression(child) }.last || "0"
      when "send"
        left = expression(node[:receiver])
        right = expression(node[:argument])
        operator = node[:operator]
        if %w[+ - *].include?(operator)
          arithmetic(operator, left, right)
        else
          predicate = { "<" => "slt", "<=" => "sle", ">" => "sgt", ">=" => "sge", "==" => "eq" }.fetch(operator)
          bit, result = temp, temp
          emit "#{bit} = icmp #{predicate} i64 #{left}, #{right}"
          emit "#{result} = zext i1 #{bit} to i64"
          result
        end
      when "if"
        condition = truth(node[:condition])
        yes, no, done = label, label, label
        emit "br i1 #{condition}, label %#{yes}, label %#{no}"
        block(yes)
        store(@results.fetch(node.object_id), expression(node[:then]))
        emit "br label %#{done}"
        block(no)
        store(@results.fetch(node.object_id), expression(node[:else]))
        emit "br label %#{done}"
        block(done)
        load(@results.fetch(node.object_id))
      when "while"
        check, body, done = label, label, label
        emit "br label %#{check}"
        block(check)
        remaining, available = load("%budget"), temp
        emit "#{available} = icmp sgt i64 #{remaining}, 0"
        guard(available)
        next_remaining = temp
        emit "#{next_remaining} = sub i64 #{remaining}, 1"
        store("%budget", next_remaining)
        condition = truth(node[:condition])
        emit "br i1 #{condition}, label %#{body}, label %#{done}"
        block(body)
        expression(node[:body])
        emit "br label %#{check}"
        block(done)
        "0"
      end
    end

    def find_branches(value)
      case value
      when Hash
        if value[:op] == "if"
          @results[value.object_id] = temp
        end
        value.each_value { |child| find_branches(child) }
      when Array
        value.each { |child| find_branches(child) }
      end
    end

    def prepare_locals(shared_budget: false)
      block("entry")
      @locals = @types.to_h { |name, _type| [name, temp] }
      @results = {}
      find_branches(@method[:body])
      (@locals.values + @results.values + (shared_budget ? [] : ["%budget"])).each { |pointer| emit "#{pointer} = alloca i64, align 8" }
      store("%budget", LOOP_BUDGET.to_s) unless shared_budget
      @method[:parameters].each_with_index do |name, index|
        pointer = temp
        emit "#{pointer} = getelementptr i64, ptr %arguments, i64 #{index}"
        store(@locals.fetch(name), load(pointer))
      end
    end

    def result_type
      @method[:body][:native_type]
    end

    def compile
      return "" unless eligible?
      prepare_locals
      result = expression(@method[:body])
      kind = { integer: 0, nil: 1, boolean: 2 }.fetch(@method[:body][:native_type])
      boxed = temp
      emit "#{boxed} = call i64 @tumbler_immediate(i64 #{result}, i32 #{kind})"
      store("%result", boxed)
      emit "ret i32 1"
      block("bailout")
      emit "ret i32 0"
      "define hidden i32 @tumbler_fast_body_#{@index}(ptr %arguments, ptr %result) {\n#{@lines.join("\n")}\n}\n"
    end
  end
end
