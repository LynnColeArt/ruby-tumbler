# frozen_string_literal: true

module Tumbler
  # Parsing stays in Prism and the shared Ruby frontend. This compilation unit
  # closes class/constant definitions, not the live method lookup of instances.
  class OwnedObjectNames < Array
    attr_reader :selectors
    def initialize(names, selectors)
      super(names)
      @selectors = selectors
    end
    CORE = %w[new + - * < <= > >= == bytesize [] []= << size length keys clear equal? freeze frozen? to_s call each read gets rewind close write puts flush].freeze
    def selector(name)
      unless @selectors.include?(name) || CORE.include?(name)
        raise Unsupported, "owned objects: uncompiled/unreviewed send #{name}"
      end
      @selectors.index(name) || (@selectors << name).length - 1
    end
  end

  class OwnedObjects
    attr_reader :literals, :owner, :methods, :names, :classes, :ivars
    def initialize(source, top)
      unless !top.empty? && top.all? { |n| n.is_a?(Prism::ClassNode) && n.constant_path.is_a?(Prism::ConstantReadNode) }
        raise Unsupported, 'owned objects: only top-level named class definitions'
      end
      @classes = top.map { |n| {name: n.constant_path.name.to_s, parent: -1, methods: {}, private: []} }
      if @classes.any? { |c| Object.const_defined?(c[:name], false) }
        raise Unsupported, 'owned objects: reopening an existing runtime constant is unsupported'
      end
      raise Unsupported, 'owned objects: duplicate classes' unless @classes.map { |c| c[:name] }.uniq.length == @classes.length
      raise Unsupported, 'owned objects: at most 64 classes' if @classes.length > 64
      @methods, @literals, @ivars, selectors = [], [], [], []
      top.each_with_index do |node, class_id|
        klass = @classes[class_id]
        if node.superclass
          parent = node.superclass
          index = parent.is_a?(Prism::ConstantReadNode) && @classes.index { |c| c[:name] == parent.name.to_s }
          raise Unsupported, 'owned objects: superclass must be a previously defined compiled class' unless index && index < class_id
          klass[:parent] = index
        end
        visibility = false
        (node.body&.body || []).each do |child|
          if child.is_a?(Prism::DefNode)
            raise Unsupported, 'owned objects: overriding Kernel#raise is unsupported' if child.name == :raise
            klass[:private] << child.name.to_s if visibility || child.name == :initialize
          elsif child.is_a?(Prism::CallNode) && !child.receiver && !child.arguments && !child.block && %i[private public].include?(child.name)
            visibility = child.name == :private
          else
            raise Unsupported, 'owned objects: class bodies support instance definitions and public/private markers only'
          end
        end
        front = OwnedFrontend.new(source, owner: klass[:name])
        definitions = (node.body&.body || []).any? { |n| n.is_a?(Prism::DefNode) } ? front.compile : []
        raise Unsupported, front.rejected.inspect unless front.rejected.empty?
        offset = @literals.length
        remap = lambda do |value|
          case value
          when Hash
            value = value.transform_values { |v| remap.call(v) }
            if value[:op] == 'string'
              value[:literal] += offset
            elsif %w[ivar_read ivar_write].include?(value[:op])
              name = front.ids.fetch(value[:id])
              value[:id] = @ivars.index(name) || (@ivars << name).length - 1
            elsif value[:op] == 'lexical_constant'
              id = @classes.index { |c| c[:name] == value[:path] }
              raise Unsupported, "owned objects: unknown/qualified constant #{value[:path]}" unless id
              value = {op: 'class_value', id: id, line: value[:line]}
            end
            value
          when Array then value.map { |v| remap.call(v) }
          else value
          end
        end
        definitions.each do |method|
          name = method[:name]
          selectors << name unless selectors.include?(name)
          klass[:methods][name] = @methods.length
          @methods << remap.call(method).merge(name: "#{klass[:name]}##{name}")
        end
        @literals.concat(front.literals)
      end
      raise Unsupported, 'owned objects: no callable methods' if @methods.empty?
      raise Unsupported, 'owned objects: at most 64 instance variables' if @ivars.length > 64
      @owner = @classes.last[:name]
      @names = OwnedObjectNames.new(@methods.map { |m| m[:name] }, selectors)
      @names.selector('new')
    end
    def c
      raise Unsupported, 'owned objects: at most 256 selectors' if @names.selectors.length > 256
      selectors = @names.selectors
      parents = @classes.map { |c| c[:parent] }.join(',')
      bindings = @classes.flat_map { |c| selectors.map { |s| c[:methods].fetch(s, -1) } }.join(',')
      private_ids = @classes.flat_map { |c| c[:private].map { |s| c[:methods].fetch(s) } }
      <<~C
        static const char *object_class_names[]={#{@classes.map { |c| c[:name].to_json }.join(',')}};
        static const char *object_selectors[]={#{selectors.map(&:to_json).join(',')}};
        static const int object_parents[]={#{parents}};
        static const int object_bindings[]={#{bindings}};
        static const int object_private[]={#{private_ids.empty? ? '-1' : private_ids.join(',')}};
        static const RTClasses object_classes={#{@classes.length},#{selectors.length},#{@ivars.length},#{@classes.length-1},object_class_names,object_selectors,object_parents,object_bindings,#{private_ids.length},object_private};
      C
    end
  end
end
