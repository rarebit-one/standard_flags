require "time"

module StandardFlags
  module Operations
    # Creates the stored rule of an experiment that already ran elsewhere,
    # so its units keep their buckets: hash version 1 with the old system's
    # salt, its status, its split, its stop value, exposure epoch 1, and the
    # weight history it served, so sample ratio checks test each period's
    # exposures against the weights that served them. Import the exposures
    # themselves with Exposures::Import (`flags:import_exposures`).
    #
    #   ImportExperiment.call(:home_hero, actor:, reason: "move from the old engine",
    #                         salt: "home_hero", status: "running",
    #                         weights: { control: 34, savings: 33, privacy: 33 }, since: Time.utc(2026, 11, 4, 4, 13, 2),
    #                         history: [ { since: Time.utc(2026, 10, 1), weights: { control: 50, savings: 50, privacy: 0 } } ])
    #
    # * `weights:` are whole percentages summing to 100 (stored × 100, in
    #   basis points). The flag's declared variants must be in the old
    #   system's order: version 1 lays the weights out in that order.
    # * `since:` is when the current weights started serving; `history:`
    #   lists the periods before it (`{ since:, weights: }`, oldest first,
    #   each starting before the next), all naming the same variants.
    #   Times are Times or ISO 8601 strings, none in the future.
    # * `status:` is "draft", "running", "paused" or "stopped"; a stopped
    #   rule needs `stop_value:` (what it serves everyone).
    #
    # Refused unless the flag is an experiment that declares `bucketing: {
    # version: 1, salt: }` with this salt (so the salt is fixed in code, and
    # a fresh restart can't replace it), the store keeps the exposure ledger
    # and the weight history, and the flag has no stored rule yet. Audited
    # (`standard_flags.flag.imported`, with the history).
    class ImportExperiment < Base
      PERCENT = Bucket::BUCKETS / 100

      arguments required: %i[salt status weights since], optional: %i[history stop_value]

      private

      def event = Events::FLAG_EVENTS[:imported]

      def perform
        Experiments.experiment!(definition)
        check_bucketing!
        check_store!
        unless @rule.lock_version.zero? && @rule.draft?
          raise Failure.new(:invalid, ":#{@key} already has a stored rule (revision #{@rule.lock_version}); " \
                                      "ImportExperiment only creates one")
        end

        periods = periods!
        status = status!
        @rule = tx.save_rule(@rule, hash_version: 1, salt: arg(:salt), status: status, percentage_bps: nil,
                                    variant_weights: periods.last["weights"], stop_value: stop_value!(status),
                                    exposure_epoch: 1, weight_history: periods)
        { epoch: 1, history: periods }
      end

      def check_bucketing!
        salt = arg(:salt)
        raise Failure.new(:invalid, "salt must be a non-blank String") unless salt.is_a?(String) && !salt.strip.empty?

        declared = definition.bucketing
        unless declared&.version == 1 && declared.salt == salt
          raise Failure.new(:invalid, ":#{@key} must declare bucketing: { version: 1, salt: #{salt.inspect} } in config/flags.rb " \
                                      "before its rule is imported, so its buckets are fixed in code")
        end
      end

      def check_store!
        return if Runtime.exposures? && Runtime.store.experiment_columns?

        raise Failure.new(:invalid, "the store keeps no exposure ledger or weight history; run " \
                                    "bin/rails g standard_flags:migrations and migrate")
      end

      def status!
        status = arg(:status).to_s
        return status if Runtime::Values::STATUSES.include?(status)

        raise Failure.new(:invalid, "status #{arg(:status).inspect} is not one of #{Runtime::Values::STATUSES.join('/')}")
      end

      def stop_value!(status)
        value = arg(:stop_value)
        raise Failure.new(:invalid, "a stopped rule needs stop_value: (what it serves everyone)") if value.nil? && status == "stopped"

        value.nil? ? nil : validate.value!(definition, value, "stop_value")
      end

      # The weight history: `history:` then the current weights, each
      # `{ "epoch" => 1, "since" =>, "weights" => basis points }`.
      def periods!
        history = arg(:history) || []
        raise Failure.new(:invalid, "history must be a list of { since:, weights: }") unless history.is_a?(Array)

        given = history.map do |period|
          period = period.to_h.transform_keys(&:to_sym) if period.respond_to?(:to_h)
          raise Failure.new(:invalid, "history must be a list of { since:, weights: }") unless period.is_a?(Hash)

          [ period[:since], period[:weights] ]
        end
        periods = (given + [ [ arg(:since), arg(:weights) ] ]).map do |since, weights|
          { "epoch" => 1, "since" => time!(since).iso8601(6), "weights" => weights!(weights) }
        end
        check_periods!(periods)
        periods
      end

      def check_periods!(periods)
        starts = periods.map { |period| period["since"] }
        raise Failure.new(:invalid, "each period must start after the one before it") unless starts.each_cons(2).all? { |a, b| a < b }

        variants = periods.last["weights"].keys.sort
        return if periods.all? { |period| period["weights"].keys.sort == variants }

        raise Failure.new(:invalid, "every period must name the same variants (#{variants.join(', ')}); an experiment's variant set is fixed")
      end

      def weights!(weights)
        unless weights.is_a?(Hash) && weights.values.all? { |w| w.is_a?(Integer) && w >= 0 } && weights.values.sum == 100
          raise Failure.new(:invalid, "weights must be whole percentages summing to 100, got #{weights.inspect}")
        end

        validate.weights!(definition, weights.transform_values { |percent| percent * PERCENT })
      end

      def time!(value)
        time = value.is_a?(String) ? Time.iso8601(value) : value
        raise Failure.new(:invalid, "since must be a Time or an ISO 8601 string, got #{value.inspect}") unless time.respond_to?(:to_time)

        time = time.to_time.utc
        raise Failure.new(:invalid, "since #{time.iso8601} is in the future") if time > Time.now.utc

        time
      rescue ArgumentError
        raise Failure.new(:invalid, "since #{value.inspect} is not an ISO 8601 time")
      end
    end
  end
end
