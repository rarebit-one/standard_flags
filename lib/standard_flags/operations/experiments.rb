require "securerandom"

module StandardFlags
  module Operations
    # Changes an experiment's split, keeping its variant set: the new
    # weights name exactly the variants the current ones do (a weight may
    # be 0), summing to 10,000. Units already exposed keep their variant
    # (experiments are sticky); the new weights apply to units not yet
    # exposed. The change starts a new period in the epoch's weight
    # history, which sample ratio checks compare exposures against. Use
    # SetVariants for an experiment's first split.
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
        { epoch: @rule.exposure_epoch }
      end
    end

    # Paused or stopped → running. Without `fresh:` (or with `fresh: false`)
    # it is Start: the exposure epoch and salt are kept, so every unit
    # exposed before is served its variant again. `fresh: true` starts a new
    # epoch with a new salt instead: earlier exposures stop counting and
    # every unit is hashed afresh (a declared `bucketing:` salt is replaced
    # too). Audited either way, with `fresh:` and the epoch.
    class Restart < Base
      arguments optional: %i[fresh]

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

        attributes = { status: "running" }
        attributes.merge!(exposure_epoch: @rule.exposure_epoch + 1, salt: SecureRandom.hex(16)) if fresh
        save!(attributes)
        { fresh: fresh == true, epoch: @rule.exposure_epoch }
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
    end
  end
end
