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
    # fails (and rolls back) the plan operation driving it. A target changed
    # outside the plan between what the operation read (drift, current_bps,
    # check_start!) and its write refuses with :target_drift.

    # A flag's runtime rule, ramped through the audited Ramp operation (then
    # Start, if the rule isn't running) and halted through Pause. Each writes
    # its own `standard_flags.flag.*` audit row, as the plan's actor, inside
    # the plan operation's transaction. Ramp and Start expect the rule
    # revision (lock_version) the plan operation's checks read, so a Pause
    # (or any change) landing in between is never undone: the write is
    # refused as stale under the rule's lock, and the plan operation fails
    # with :target_drift. On Postgres the first write's row lock then holds
    # until the plan's transaction commits. The flag has no population of its own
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
      # Variant weights with no percentage split every unit (an experiment
      # after SetVariants and Start), so that reads as 10,000; no percentage
      # and no weights is no split at all.
      def current_bps
        current = rule
        return 0 unless current&.running?

        current.percentage_bps || (current.weights.any? ? Bucket::BUCKETS : 0)
      end

      # A fallthrough set to the rollout value since the stage started is
      # drift too: the rule then serves the rollout to every unit, whatever
      # the percentage.
      def drift(stage_bps)
        current = rule
        everyone = fallthrough_rollout(current)
        return nil if current&.running? && current.percentage_bps == stage_bps && everyone.nil?

        observed = { status: current&.status || "none", percentage_bps: current&.percentage_bps }
        everyone.nil? ? observed : observed.merge(fallthrough_value: everyone)
      end

      # A rule whose fallthrough already serves the rollout value to every
      # unit serves it to everyone at every stage, so the plan would ramp
      # (and measure) nothing.
      def check_start!
        rollout = fallthrough_rollout(rule)
        return unless rollout

        raise Operations::Failure.new(:invalid, "#{label} already serves #{rollout} to every unit through its fallthrough " \
                                                "value; clear it (SetValue value: nil) before starting or resuming a plan")
      end

      def salt
        rule&.salt
      end

      def population
        nil
      end

      # Read fresh from the store (not the process cache), so a decision is
      # never made on a rule another process changed a moment ago; kept
      # until this target changes the rule itself. nil without one.
      def rule
        return @rule if defined?(@rule)

        @rule = Runtime.enabled? ? Runtime.store.load.rules.find { |candidate| candidate.key == key } : nil
      end

      # Ramp (unless the rule is at `bps`), then Start (unless it is
      # running), each expecting the revision the plan read: the rule as
      # the checks saw it (0 when there was none: "no stored rule", which
      # only the write that creates the rule passes), then as the Ramp left
      # it. A rule someone else
      # already left serving `bps` (a Restart or Start that committed after
      # the read) leaves nothing to do: the plan carries on with the rule as
      # it is now, on its current epoch. Any other change refuses
      # (:target_drift).
      def apply_bps!(bps, actor:, reason:)
        revision = rule ? rule.lock_version : 0
        revision = run(Operations::Ramp, actor, reason, revision, bps: bps)[:revision] unless rule&.percentage_bps == bps
        forget
        run(Operations::Start, actor, reason, revision) unless serving?(bps)
      rescue Operations::Failure => e
        raise unless e.code == :stale_revision

        forget
        return if serving?(bps)

        raise Operations::Failure.new(:target_drift, "#{label} was changed outside the plan while it was moving to " \
                                                     "#{Plans.percent(bps)} (revision #{rule&.lock_version.inspect}, not " \
                                                     "#{revision.inspect}); a plan never undoes that")
      end

      # Not pinned: a pause is the safe direction, and a change that raced
      # it must not turn it into a refused pause.
      def halt!(actor:, reason:)
        run(Operations::Pause, actor, reason, nil) if rule&.running?
      end

      private

      # The rollout value, when the rule's fallthrough serves it too.
      def fallthrough_rollout(current)
        return unless current&.fallthrough_value

        rollout = current.rollout_value || (Runtime.wire(true) if registry[key]&.boolean?)
        rollout if rollout && current.fallthrough_value == rollout
      end

      def forget
        remove_instance_variable(:@rule) if defined?(@rule)
      end

      # Running at `bps`, with no fallthrough serving the rollout to all.
      def serving?(bps)
        current = rule
        current&.running? && current.percentage_bps == bps && fallthrough_rollout(current).nil?
      end

      # The operation's value, expecting `revision` (nil: unchecked).
      def run(operation, actor, reason, revision, **args)
        forget
        result = operation.call(key, actor: actor, reason: reason, registry: registry, expected_revision: revision, **args)
        return result.value if result.success?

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
