# frozen_string_literal: true
require 'json'
require 'digest'
require_relative 'vm_body'

module Tumbler
  module ClassLoader
    # The reviewed Rails 8.1.2 definitions are SafeBuffer#initialize(_str="")
    # forwarding to String, and String#html_safe constructing that SafeBuffer.
    # Matching an arbitrary redefinition to its own source is not a proof.
    SAFE_SOURCE_SHA256 = '9b8aca9981b4cf9d96aa959ffbdbdd37e15e258c12e393e662444793b3fe7aad'
    BUFFER_SOURCE_SHA256 = '3273ae55826b56e2e86e0d71fbb2dea8faa2a2eb468951714760a55e501abe70'
    module_function

    def vm_body(method)
      VMBody.canonical(RubyVM::InstructionSequence.of(method)&.to_a&.[](10..13))
    end

    def source_bodies(path)
      results = []
      visit = ->(value) do
        if value.is_a?(Array)
          results << value if value[0] == 'YARVInstructionSequence/SimpleDataFormat' && value[9] == :method
          value.each { |child| visit.call(child) }
        elsif value.is_a?(Hash)
          value.each_value { |child| visit.call(child) }
        end
      end
      visit.call(RubyVM::InstructionSequence.compile_file(path).to_a)
      results
    end

    def original_body?(method, sha256: SAFE_SOURCE_SHA256)
      path, line = method.source_location
      return false unless path && File.file?(path)
      return false unless Digest::SHA256.file(path).hexdigest == sha256
      candidates = source_bodies(path).select { |body| body[5] == method.name.to_s && body[8] == line }
      candidates.length == 1 && VMBody.canonical(candidates[0][10..13]) == vm_body(method)
    end

    def install(directory, source:)
      directory = File.expand_path(directory)
      manifest = JSON.parse(File.read("#{directory}/manifest.json"))
      abi = [RUBY_ENGINE, RUBY_VERSION, RUBY_PATCHLEVEL, RUBY_REVISION, RUBY_PLATFORM, [0].pack('J').bytesize]
      raise 'runtime mismatch' unless abi == manifest.fetch('ruby_abi')
      raise 'source hash mismatch' unless Digest::SHA256.file(source).hexdigest == manifest.fetch('source_sha256')
      owner = manifest.fetch('owner').split('::').inject(Object) { |scope, name| scope.const_get(name, false) }
      expected = Marshal.load(File.binread("#{directory}/expected.marshal"))
      originals, visibility = {}, {}
      manifest.fetch('methods').each do |entry|
        name = entry.fetch('name')
        method = owner.instance_method(name)
        raise "changed body/owner: #{name}" unless method.owner == owner && vm_body(method) == VMBody.canonical(expected.fetch(name))
        originals[name] = method
        visibility[name] = owner.private_method_defined?(name) ? :private : owner.protected_method_defined?(name) ? :protected : :public
      end
      manifest.fetch('aliases', {}).each do |name, target|
        method = owner.instance_method(name)
        raise "changed alias body/owner: #{name}" unless method.owner == owner && vm_body(method) == VMBody.canonical(expected.fetch(target))
        originals[name] = method
        visibility[name] = owner.private_method_defined?(name) ? :private : owner.protected_method_defined?(name) ? :protected : :public
      end
      @loaded_units ||= {}
      raise 'native unit already loaded; use a fresh process' if @loaded_units.key?(directory)
      sites = manifest.fetch('sites').map do |entry|
        if entry['chilled_literal']
          # No names or self occur in a literal factory. Compile with the
          # original literal encoding and the VM's unspecified freeze policy.
          code = "# encoding: #{entry.fetch('chilled_literal').fetch('encoding')}\n-> { #{entry.fetch('source')} }"
          next RubyVM::InstructionSequence.compile(code, source, source, entry.fetch('line') - 1,
            frozen_string_literal: nil).eval
        end
        params = entry.fetch('arity').times.map { |i| "__v#{i}" }.join(', ')
        openings = manifest.fetch('scopes').map { |kind, name| "#{kind} #{name}" }
        code = (openings + ["->(#{params}) { #{entry.fetch('source')} }"] + Array.new(openings.length, 'end')).join("\n")
        # Prefix namespace openers precede the Proc's constant/call expression.
        # Map that expression to its original line, including warning messages.
        eval(code, TOPLEVEL_BINDING, source, entry.fetch('line') - openings.length)
      end
      safe_class = safe_candidate if manifest.fetch('safe_interpolation')
      require "#{directory}/tumbler_class.so"
      installer = TumblerClassNative.method(:install)
      @loaded_units[directory] = installer
      if manifest['tag_sink']
        installer.call(owner, sites, safe_class, tag_sink_candidate)
      elsif manifest['original_bodies'] || manifest.dig('string_append', 'original_entry')
        installer.call(owner, sites, safe_class, manifest.fetch('methods').map { |entry| originals.fetch(entry.fetch('name')) })
      else
        installer.call(owner, sites, safe_class)
      end
      manifest.fetch('methods').each do |entry|
        next unless entry['ruby_entry']
        # Capture &block in a Ruby method frame: rb_block_proc and bind_call
        # normalize Proc subclasses/singleton classes and can lose identity.
        # The native endpoint receives the actual Proc as an ordinary value.
        openings = manifest.fetch('scopes').map { |kind, name| "#{kind} #{name}" }
        values = ['self'] + entry.fetch('parameters')
        body = "def #{entry.fetch('name')}(#{entry.fetch('ruby_parameters')}); ::TumblerClassNative.#{entry.fetch('ruby_entry')}(#{values.join(', ')}); end"
        code = (openings + [body] + Array.new(openings.length, 'end')).join("\n")
        eval(code, TOPLEVEL_BINDING, source, entry.fetch('line') - openings.length)
      end
      visibility.each { |name, mode| owner.send(mode, name) }
      {owner: owner, originals: originals, manifest: manifest, stats: TumblerClassNative.method(:stats)}
    end

    def tag_sink_candidate
      return unless safe_candidate && defined?(ActionView::OutputBuffer)
      output = ActionView::OutputBuffer
      append = output.instance_method(:<<)
      return unless append.owner == output && original_body?(append, sha256: BUFFER_SOURCE_SHA256)
      %i[to_s html_safe?].each do |name|
        method = ActiveSupport::SafeBuffer.instance_method(name)
        return unless method.owner == ActiveSupport::SafeBuffer && original_body?(method)
      end
      output
    rescue NameError
      nil
    end

    def safe_candidate
      return unless defined?(ActiveSupport::SafeBuffer)
      html = String.instance_method(:html_safe)
      initialize = ActiveSupport::SafeBuffer.instance_method(:initialize)
      ActiveSupport::SafeBuffer if html.owner == String && initialize.owner == ActiveSupport::SafeBuffer &&
                                  original_body?(html) && original_body?(initialize)
    rescue NameError
      nil
    end
  end
end
