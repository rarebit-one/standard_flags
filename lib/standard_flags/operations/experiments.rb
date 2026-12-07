require "securerandom"

module StandardFlags
  module Operations
    # Changes an experiment's split, keeping its variant set: the new
    # weights name exactly the variants the current ones do (a weight may
    # be 0), summing to 10,000. On a sticky experiment (the default), units
    # already exposed keep their variant and the new weights apply to units
    # not yet exposed. A `sticky: false` experiment hashes every unit again,
    # so returning units can move to another variant; the Result warns, and
    # the epoch's sample ratio check can't be tested after the change. The
    # change starts a new period in the epoch's weight history, which
    # sample ratio checks compare exposures against. Use SetVariants for an
    # experiment's first split.
    class SetWeights < Base
      scope "flags:ramp"
      arguments required: %i[weights]

      private

      def event = Events::FLAG_EVENTS[:weights_set]

      def perform
        Experiments.experiment!(definition)
        current = validate.stored_shape(definition) { @rule.weights }
        raise Failure.new(:invalid, ":#{@key} has no variant weights yet; set the first split with SetVariants") if current.empty?

        weights = validate.weights!(definition, arg(:weights))
        unless weights.keys.sort == current.keys.sort
          raise Failure.new(:invalid, "weights must name the variants the split has (#{current.keys.join(', ')}), " \
                                      "not #{weights.keys.join(', ')}; an experiment's variant set is fixed")
        end
        validate.v1_split!(definition, @rule.hash_version, @rule.percentage_bps, weights)
        save!(variant_weights: weights)
        unless definition.sticky?
          warn_caller(":#{@key} is sticky: false, so units already exposed are hashed again under the new weights and " \
                      "may change variant; its sample ratio can't be tested in this epoch from now on (Restart fresh to test again)")
        end
        { epoch: @rule.exposure_epoch }
      end
    end

    # Paused or stopped → running. Without `fresh:` (or with `fresh: false`)
    # it is Start: the exposure epoch and salt are kept, so every unit
    # exposed before is served its variant again. `fresh: true` starts a new
    # epoch with a new salt instead: earlier exposures stop counting and
    # every unit is hashed afresh. With `weights:` (fresh only) the new
    # epoch also takes a new split, any of the flag's variants: the way to
    # change an exposed experiment's variant set. Audited
    # either way, with `fresh:` and the epoch.
    #
    # Refused:
    # * `fresh: true` for a flag that declares `bucketing:`: its salt is in
    #   code (and can't be restored once replaced). To re-roll it, remove
    #   the declaration in a pull request first.
    # * `fresh: true` on a store without the exposure ledger, which keeps
    #   no epoch.
    # * a restart in the same epoch of a sticky flag whose exposures were
    #   purged after its weights changed in that epoch: the purged units
    #   would be hashed again under the current weights, and some would get
    #   another variant. Restart fresh instead.
    class Restart < Base
      arguments optional: %i[fresh weights]

      private

      def event = Events::FLAG_EVENTS[:restarted]

      def extra_cohort_keys
        validate.attachments(definition, @rule)
      end

      def perform
        unless definition.logs_exposures?
          raise Failure.new(:invalid, ":#{@key} records no exposures; use Start (Restart is for experiments and log_exposure flags)")
        end
        unless @rule.paused? || @rule.stopped?
          raise Failure.new(:invalid, ":#{@key} is #{@rule.status}; only a paused or stopped rule can restart")
        end

        fresh = arg(:fresh)
        raise Failure.new(:invalid, "fresh must be true or false") unless [ true, false, nil ].include?(fresh)

        plan_guard!(fresh)
        attributes = { status: "running" }
        if fresh
          fresh_epoch!(attributes)
        else
          raise Failure.new(:invalid, "weights: needs fresh: true (a new epoch); change this epoch's split with SetWeights") if args.key?(:weights)

          purged_split!
        end
        save!(attributes)
        { fresh: fresh == true, epoch: @rule.exposure_epoch }
      end

      def fresh_epoch!(attributes)
        if definition.bucketing
          raise Failure.new(:invalid, ":#{@key} declares bucketing: in config/flags.rb, so its salt is fixed in code and a " \
                                      "fresh restart can't replace it; remove the declaration in a pull request to re-roll it")
        end
        raise Failure.new(:invalid, "the store keeps no exposure epochs; run bin/rails g standard_flags:migrations and migrate") unless Runtime.exposures?

        attributes.merge!(exposure_epoch: @rule.exposure_epoch + 1, salt: SecureRandom.hex(16))
        return unless args.key?(:weights)

        weights = validate.weights!(definition, arg(:weights))
        validate.v1_split!(definition, @rule.hash_version, @rule.percentage_bps, weights)
        attributes[:variant_weights] = weights
      end

      # A plan's evidence is its target's units, so a fresh restart (a new
      # salt) under a running or halted plan would carry the plan on with
      # different units. A halted plan checks no guards, so even a restart in
      # the same epoch would serve its rollout with nothing watching;
      # ResumePlan does that with the guards back on. A running plan's tick
      # still checks the target, so a same-epoch restart under it is allowed.
      def plan_guard!(fresh)
        run = Plans.active_flag_run(@key)
        return unless run && (fresh || run.halted?)

        plan = "plan :#{run.plan} (run #{run.id}) is #{run.status} on #{run.target_label}"
        if fresh
          raise Failure.new(:plan_active, "#{plan}; a fresh restart would re-salt its units mid-plan, so cancel the plan " \
                                          "(CancelPlan) first")
        end

        resume = @rule.paused? ? "resume the plan (ResumePlan), which restarts the flag with its guards checked, or " : ""
        raise Failure.new(:plan_active, "#{plan} and checks no guards while halted, so a restart would serve its rollout " \
                                        "unwatched; #{resume}cancel the plan (CancelPlan) first")
      end

      # Units whose exposures a purge deleted are hashed again when the rule
      # serves; under the epoch's weights and a percentage no lower than any
      # it served, that gives each its variant back. If the weights changed
      # (or may have, before the history), it doesn't; nor if the
      # percentage is now lower than one that admitted them, which would
      # leave some outside it.
      def purged_split!
        return unless definition.sticky? && @rule.purged?

        purged_weights! if @rule.weights.any?
        peak = @rule.percentage_peak
        current = @rule.percentage_bps || Bucket::BUCKETS
        return if peak.nil? || peak <= current

        raise Failure.new(:invalid, ":#{@key}'s exposures were purged in this epoch, and its percentage is now #{current} bps, " \
                                    "below the #{peak} that admitted units in it, so a restart in the same epoch would leave " \
                                    "some purged units outside the percentage, off their variant; ramp back to #{peak} first, or " \
                                    "restart with fresh: true (a new epoch)")
      end

      def purged_weights!
        periods = @rule.weight_periods
        return if periods.any? && periods.all? { |period| period["since"] && period["weights"] == @rule.weights.to_h }

        raise Failure.new(:invalid, ":#{@key}'s exposures were purged in this epoch, after its weights changed, so a restart in " \
                                    "the same epoch would hash those units again under the current weights and move some to " \
                                    "another variant; restart with fresh: true (a new epoch)")
      end
    end

    # Sets the rule's description: what the experiment tests, its owner's
    # notes. `description: nil` clears it. Needs the experiment columns
    # migration.
    class SetDescription < Base
      MAX = 2_000

      arguments required: %i[description]

      private

      def event = Events::FLAG_EVENTS[:described]

      def perform
        unless Runtime.store.experiment_columns?
          raise Failure.new(:invalid, "the store keeps no rule descriptions; run bin/rails g standard_flags:migrations and migrate")
        end

        description = arg(:description)
        raise Failure.new(:invalid, "description must be a String or nil") unless description.nil? || description.is_a?(String)

        description = description&.strip
        description = nil if description&.empty?
        raise Failure.new(:invalid, "description is longer than #{MAX} characters") if description && description.length > MAX

        save!(description: description)
        nil
      end
    end

    # Shared checks for experiment operations.
    module Experiments
      module_function

      def experiment!(definition)
        return if definition.experiment?

        raise Failure.new(:invalid, ":#{definition.key} is a #{definition.kind}, not an experiment; use SetVariants")
      end

      # Whether the rule's variant set is fixed: an experiment whose current
      # epoch has exposures. Its weights then change only through SetWeights
      # (same variants, a weight may be 0), and its variant set only with a
      # new epoch (Restart fresh: true, weights:). Inside a write the rule is
      # locked, and claims lock it too, so none lands between the check and
      # the change.
      def variant_set_fixed?(definition, rule)
        return false unless definition.experiment? && rule&.id && Runtime.exposures?

        Runtime.store.count_exposures(rule.id, epoch: rule.exposure_epoch).values.sum.positive?
      end
    end
  end
end
