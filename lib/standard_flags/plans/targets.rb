module StandardFlags
  module Plans
    # What a plan ramps. Both kinds answer the same questions:
    #
    # * current_bps            — the percentage it serves now (basis points);
    # * apply_bps!(bps, actor:, reason:) — serve `bps` from now on;
    # * halt!(actor:, reason:) — stop serving the rollout (a pause);
    # * salt                   — what its units are bucketed with, kept in
    #                            the audit trail;
    # * population             — how many units the current stage has
    #                            reached, for `min_sample:` (nil when it
    #                            can't say);
    # * drift(stage_bps)       — nil when it is on the stage the run says it
    #                            is on, else what was observed (a Hash): a
    #                            person paused, stopped or ramped it outside
    #                            the plan, which a plan must never undo;
    # * check_start!           — raises when a plan can't sensibly start on it.
    #
    # Each raises Operations::Failure when the change is refused, which
    # fails (and rolls back) the plan operation driving it.

    # A flag's runtime rule, ramped through the audited Ramp operation (then
    # Start, if the rule isn't running) and halted through Pause. Each writes
    # its own `standard_flags.flag.*` audit row, as the plan's actor, inside
    # the plan operation's transaction. The flag has no population of its own
    # yet, so a plan with `min_sample:` on a flag needs `sample:`. (The seam:
    # for a flag that logs exposures, `population` can count the current
    # epoch's exposures since the stage started, once the ledger offers a
    # per-stage count.)
    class FlagTarget
      attr_reader :key, :registry

      def initialize(key, registry:)
        @key = key.to_s.to_sym
        @registry = registry
      end

      def type = FLAG_TARGET
      def label = "#{FLAG_TARGET}:#{key}"

      # What the rule serves: its percentage while it runs, else nothing.
      def current_bps
        current = rule
        current&.running? ? current.percentage_bps || 0 : 0
      end

      def drift(stage_bps)
        current = rule
        return nil if current&.running? && current.percentage_bps == stage_bps

        { status: current&.status || "none", percentage_bps: current&.percentage_bps }
      end

      # A rule whose fallthrough already serves the rollout value to every
      # unit serves it to everyone at every stage, so the plan would ramp
      # (and measure) nothing.
      def check_start!
        current = rule
        return unless current&.fallthrough_value

        definition = registry[key]
        rollout = current.rollout_value || (Runtime.wire(true) if definition&.boolean?)
        return unless rollout && current.fallthrough_value == rollout

        raise Operations::Failure.new(:invalid, "#{label} already serves #{rollout} to every unit through its fallthrough " \
                                                "value; clear it (SetValue value: nil) before starting a plan")
      end

      def salt
        rule&.salt
      end

      def population
        nil
      end

      def apply_bps!(bps, actor:, reason:)
        run(Operations::Ramp, actor, reason, bps: bps) unless rule&.percentage_bps == bps
        run(Operations::Start, actor, reason) unless rule&.running?
      end

      def halt!(actor:, reason:)
        run(Operations::Pause, actor, reason) if rule&.running?
      end

      private

      # Read fresh from the store (not the process cache), so a decision is
      # never made on a rule another process changed a moment ago; kept
      # until this target changes the rule itself.
      def rule
        return @rule if defined?(@rule)

        @rule = Runtime.enabled? ? Runtime.store.load.rules.find { |candidate| candidate.key == key } : nil
      end

      def run(operation, actor, reason, **args)
        remove_instance_variable(:@rule) if defined?(@rule)
        result = operation.call(key, actor: actor, reason: reason, registry: registry, **args)
        return result if result.success?

        raise Operations::Failure.new(result.code, "#{operation.operation_name} :#{key} failed: #{result.errors.join('; ')}")
      end
    end

    # An app record, found through its `plan_target`'s `find:`. The gem never
    # writes it: `apply_bps!` and `halt!` are the app's, and run inside the
    # plan operation's transaction (one database transaction with the
    # ActiveRecord stores), so a refused plan step leaves the record as it
    # was. A pause stops the rollout reaching new units; what happens to units
    # already reached stays the app's business.
    class RecordTarget
      REQUIRED = %i[current_bps apply_bps! halt! salt population].freeze

      attr_reader :type, :key, :record

      def initialize(type, key, record)
        @type = type.to_sym
        @key = key.to_s
        @record = record
        missing = REQUIRED.reject { |name| record.respond_to?(name) }
        return if missing.empty?

        raise Operations::Failure.new(:invalid, "#{label} doesn't answer #{missing.join(', ')}")
      end

      def label = "#{type}:#{key}"

      def current_bps
        bps = record.current_bps
        bps = 0 if bps.nil?
        return bps if bps.is_a?(Integer) && bps.between?(0, Bucket::BUCKETS)

        raise Operations::Failure.new(:invalid, "#{label} current_bps must be 0..#{Bucket::BUCKETS}, not #{bps.inspect}")
      end

      def salt
        record.salt&.to_s
      end

      def drift(stage_bps)
        bps = current_bps
        bps == stage_bps ? nil : { current_bps: bps }
      end

      def check_start!; end

      def population
        count = record.population
        count.nil? || (count.is_a?(Integer) && count >= 0) ? count : raise(Error, "#{label} population must be a count")
      end

      def apply_bps!(bps, actor:, reason:) # rubocop:disable Lint/UnusedMethodArgument
        record.apply_bps!(bps, actor: actor)
      end

      def halt!(actor:, reason:) # rubocop:disable Lint/UnusedMethodArgument
        record.halt!(actor: actor)
      end
    end

    # What a guard and `sample:` are called with: the run, its template, its
    # target (FlagTarget or RecordTarget, whose `record` is the app's) and the
    # current stage.
    Stage = Data.define(:run_id, :plan, :target, :index, :bps, :started_at) do
      # Seconds since the stage started.
      def elapsed(now = Plans.now)
        now - started_at
      end
    end
  end
end
