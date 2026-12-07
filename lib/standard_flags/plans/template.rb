module StandardFlags
  module Plans
    # A plan template, declared in config/flags.rb: the stages a target ramps
    # through (in basis points), how long each bakes, how many units it must
    # reach, the guards watched on every tick, and what a halt does.
    #
    #   plan :careful_ramp, stages: [ 100, 1_000, 5_000, 10_000 ], bake: 24.hours, min_sample: 200,
    #                       guards: [ { name: :error_rate, max_rate: 0.02, min_trials: 100,
    #                                   counts: ->(stage) { Checkout.error_counts(since: stage.started_at) } } ],
    #                       on_halt: { harm: :pause, thin: :hold }
    #
    # * `stages:` — rising basis points, 1–10,000. Steps are capped at 50%:
    #   a stage above 5,000 must be 10,000, so the only step past half is the
    #   final jump.
    # * `bake:` — seconds (or a Duration) each stage runs before it may
    #   advance.
    # * `min_sample:` — units the stage must have reached before it may
    #   advance, from `sample:` (called with the Stage) or else the target's
    #   `population`. A stage still short of it after twice its bake halts
    #   (holds) and alerts.
    # * `guards:` — watched on every tick. Hashes build the gem's guards
    #   (see GuardBuilder): a sequential test of a rate against a ceiling
    #   (`counts:`, `max_rate:`), a sequential test against a comparison arm
    #   (`counts:` per arm, `max_increase:`), or a threshold, not sequential,
    #   for other metrics (`value:`, `max:`). Any object with `name` and
    #   `check(stage)` returning a Verdict works too.
    # * `on_halt:` — :pause (the target serves its code default, or the app
    #   record's `halt!`) or :hold (it stays where it is), for every cause, or
    #   per cause: `{ harm:, thin:, srm: }`. By default harm pauses, and a
    #   thin sample or a split mismatch holds: counting trouble isn't harm.
    # * `srm:` — false turns off the split check the tick adds for a flag
    #   that logs exposures (SplitCheck). On by default.
    # * `target:` — :flag or a declared `plan_target`; nil (the default)
    #   accepts either.
    #
    # A halted plan never resumes by itself: ResumePlan does that.
    class Template
      CAUSES = %i[harm thin srm].freeze
      ACTIONS = %i[pause hold].freeze
      DEFAULT_ON_HALT = { harm: :pause, thin: :hold, srm: :hold }.freeze
      ATTRIBUTES = %i[stages bake min_sample sample guards on_halt target description srm].freeze

      attr_reader :name, :stages, :bake, :min_sample, :sample, :guards, :on_halt, :target, :description, :srm

      def self.declare(name, attributes, plan_targets: {})
        new(name, attributes, plan_targets: plan_targets)
      end

      def initialize(name, attributes, plan_targets: {})
        @name = name.to_s.to_sym
        fail!("name must match #{Definition::KEY_FORMAT.inspect}") unless @name.to_s.match?(Definition::KEY_FORMAT)
        unknown = attributes.keys.map(&:to_sym) - ATTRIBUTES
        fail!("unknown option(s): #{unknown.join(', ')}") unless unknown.empty?

        attributes = attributes.transform_keys(&:to_sym)
        @stages = stages!(attributes[:stages])
        @bake = bake!(attributes[:bake])
        @min_sample = min_sample!(attributes[:min_sample])
        @sample = sample!(attributes[:sample])
        @guards = guards!(attributes[:guards])
        @on_halt = on_halt!(attributes[:on_halt])
        @target = target!(attributes[:target], plan_targets)
        @description = attributes[:description]&.to_s
        @srm = attributes.fetch(:srm, true)
        fail!("srm: must be true or false") unless [ true, false ].include?(@srm)
        freeze
      end

      # What a halt for `cause` (:harm, :thin, :srm) does: :pause or :hold.
      def halt_action(cause)
        on_halt.fetch(cause.to_sym, :pause)
      end

      def final_stage?(index)
        index == stages.size - 1
      end

      def summary
        { name: name, stages: stages, bake: bake, min_sample: min_sample, guards: guards.map(&:name),
          sequential: guards.to_h { |guard| [ guard.name, sequential?(guard) ] }, srm: srm, on_halt: on_halt,
          target: target, description: description }
      end

      private

      # Whether a guard says it is sequential (threshold guards don't).
      def sequential?(guard)
        guard.is_a?(SequentialGuard) || guard.is_a?(TwoArmGuard) || (guard.respond_to?(:sequential?) && guard.sequential?)
      end

      def fail!(message)
        raise DefinitionError, "plan :#{@name} #{message}"
      end

      def stages!(value)
        fail!("stages: must be a non-empty Array of basis points") unless value.is_a?(Array) && !value.empty?
        value.each do |bps|
          next if bps.is_a?(Integer) && bps.between?(1, Bucket::BUCKETS)

          fail!("stages: #{bps.inspect} is not a basis point count from 1 to #{Bucket::BUCKETS}")
        end
        fail!("stages: must rise, each above the one before") unless value.each_cons(2).all? { |a, b| b > a }
        capped = value.find { |bps| bps > Bucket::BUCKETS / 2 && bps != Bucket::BUCKETS }
        fail!("stages: #{capped} is above 50% but not 100%; steps are capped at 50% until the final jump") if capped

        value.dup.freeze
      end

      def bake!(value)
        seconds = value.is_a?(Numeric) || (defined?(ActiveSupport::Duration) && value.is_a?(ActiveSupport::Duration)) ? value.to_f : nil
        fail!("bake: must be a positive number of seconds or a Duration") unless seconds&.positive?

        seconds
      end

      def min_sample!(value)
        return nil if value.nil?
        return value if value.is_a?(Integer) && value.positive?

        fail!("min_sample: must be a positive Integer")
      end

      def sample!(value)
        return nil if value.nil?
        return value if value.respond_to?(:call)

        fail!("sample: must respond to call(stage)")
      end

      def guards!(value)
        list = Array(value).map do |guard|
          if guard.is_a?(Hash)
            begin
              GuardBuilder.build(guard)
            rescue ArgumentError => e
              fail!("guard #{guard[:name].inspect}: #{e.message}")
            rescue DefinitionError => e
              fail!(e.message)
            end
          elsif guard.respond_to?(:check) && guard.respond_to?(:name)
            guard
          else
            fail!("guards: each must be a Hash (see GuardBuilder) or respond to name and check(stage)")
          end
        end
        names = list.map { |guard| guard.name.to_sym }
        fail!("guards: #{names.find { |n| names.count(n) > 1 }} is declared twice") if names.uniq.size != names.size

        list.freeze
      end

      def on_halt!(value)
        case value
        when nil then DEFAULT_ON_HALT
        when Symbol, String
          action = value.to_sym
          fail!("on_halt: must be :pause or :hold, or a Hash of cause => action") unless ACTIONS.include?(action)
          CAUSES.to_h { |cause| [ cause, action ] }.freeze
        when Hash
          given = value.to_h { |cause, action| [ cause.to_sym, action.to_s.to_sym ] }
          bad = given.keys - CAUSES
          fail!("on_halt: unknown cause(s) #{bad.join(', ')} (#{CAUSES.join(', ')})") unless bad.empty?
          fail!("on_halt: actions must be :pause or :hold") unless (given.values - ACTIONS).empty?
          DEFAULT_ON_HALT.merge(given).freeze
        else fail!("on_halt: must be :pause or :hold, or a Hash of cause => action")
        end
      end

      def target!(value, plan_targets)
        return nil if value.nil?

        type = value.to_s.to_sym
        return type if type == FLAG_TARGET || plan_targets.key?(type)

        fail!("target: :#{type} is neither :flag nor a declared plan_target")
      end
    end

    # A record type plans can target, declared in config/flags.rb:
    #
    #   plan_target :firmware_rollout, find: ->(id) { FirmwareRollout.find_by(id: id) }
    #
    # `find` turns the stored key back into the record, which must answer
    # `current_bps`, `apply_bps!(bps, actor:)`, `halt!(actor:)`, `salt` and
    # `population` (see RecordTarget).
    TargetType = Data.define(:name, :find) do
      def self.declare(name, find:)
        name = name.to_s.to_sym
        raise DefinitionError, "plan_target name must match #{Definition::KEY_FORMAT.inspect}" unless name.to_s.match?(Definition::KEY_FORMAT)
        raise DefinitionError, "plan_target :flag is built in" if name == FLAG_TARGET
        # "cohort:<key>" and "plan:<name>" already mean something to config.authorize.
        raise DefinitionError, "plan_target :#{name} is a reserved name" if %i[cohort plan].include?(name)
        raise DefinitionError, "plan_target :#{name} find: must respond to call(key)" unless find.respond_to?(:call)

        new(name: name, find: find)
      end
    end
  end
end
