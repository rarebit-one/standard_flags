module StandardFlags
  module MCP
    # Shared by the experiment read tools: the flag must record exposures,
    # and every count goes out through `config.count_filter`. When a cell is
    # suppressed (or changed), totals, expected counts and test statistics
    # are left out too, since any of them could give it away.
    module ExperimentReads
      private

      def experiment_definition!(key)
        definition = definition!(key)
        authorize!("flags:read", definition.key)
        return definition if definition.logs_exposures?

        raise ToolError.new(:invalid_arguments, ":#{definition.key} records no exposures (not an experiment or log_exposure flag)")
      end

      def ledger!
        raise ToolError.new(:runtime_rules_off, "runtime rules are off") unless Runtime.enabled?
        raise ToolError.new(:store_error, "the store keeps no exposure ledger; run the migrations generator") unless Runtime.exposures?
      end

      def shown_counts(definition, counts)
        filtered = Exposures.filter(definition.key, counts)
        shown = { counts: filtered[:counts], suppressed: filtered[:suppressed] }
        filtered[:suppressed] ? shown : shown.merge(total: counts.values.sum)
      end

      def shown_result(result, suppressed)
        shown = { status: result.status, df: result.df }
        return shown if suppressed

        shown.merge(total: result.total, chi2: result.chi2&.round(4), p: result.p,
                    expected: result.expected.transform_values { |count| count.round(2) })
      end

      def read_store
        yield
      rescue ArgumentError => e
        raise ToolError.new(:invalid_arguments, e.message)
      rescue Runtime::StoreError => e
        raise ToolError.new(:store_error, "could not read the store (#{e.cause_class || e.class})")
      end
    end

    # An experiment (or log_exposure flag) at a glance: its rule, epoch,
    # weights and their history, description, exposure counts in the
    # current epoch, and its sample ratio status.
    class ExperimentStatus < Tool
      include ExperimentReads

      tool_name "experiment_status"
      description "Show an experiment: rule status, exposure epoch, weights and weight history, description, exposure " \
                  "counts per variant in the current epoch (through config.count_filter) and its sample ratio check."
      schema({ key: { type: "string", description: "The flag key" } }, required: %w[key])

      private

      def perform(args)
        definition = experiment_definition!(args["key"])
        ledger!
        rule = rule_for(definition.key)
        base = { key: definition.key, kind: definition.kind, sticky: definition.sticky?, unit: definition.unit,
                 values: definition.allowed_values.map { |value| Runtime.wire(value) }, rule: rule_state(rule) }
        return base.merge(epoch: nil, counts: {}, suppressed: false, srm: nil) unless rule

        read_store do
          counts = Exposures.counts(definition.key)
          srm = Exposures.srm(definition.key)
          base.merge(epoch: rule.exposure_epoch, description: rule.description, weights: rule.weights.to_h,
                     weight_history: Exposures.weight_periods(rule, rule.exposure_epoch).map { |period| period.except(:until) },
                     **shown_counts(definition, counts), srm: srm_summary(definition, srm))
        end
      end

      # The latest period's status; its p-value only when its counts show
      # unsuppressed.
      def srm_summary(definition, srm)
        latest = srm[:periods].last
        return nil unless latest

        suppressed = Exposures.filter(definition.key, latest[:counts])[:suppressed]
        { status: srm[:status], periods: srm[:periods].size, minimum: StandardFlags.config.srm_minimum,
          p: (latest[:result].p unless suppressed) }
      end
    end

    # The sample ratio check in full: per period of an epoch's weight
    # history, the counts against that period's weights, and the χ² test.
    class ExperimentSrm < Tool
      include ExperimentReads

      tool_name "experiment_srm"
      description "Check an experiment's sample ratio: per period of the epoch's weight history, exposure counts " \
                  "against that period's weights (chi-squared, alarm at p < 0.001, thin below a minimum sample)."
      schema({ key: { type: "string", description: "The flag key" },
               epoch: { type: "integer", description: "The exposure epoch (default: the current one)" } },
             required: %w[key])

      private

      def perform(args)
        definition = experiment_definition!(args["key"])
        ledger!
        read_store do
          srm = Exposures.srm(definition.key, epoch: args.fetch("epoch", :current))
          periods = srm[:periods].map do |period|
            shown = shown_counts(definition, period[:counts])
            { since: period[:since], until: period[:until], weights: period[:weights], counts: shown[:counts],
              suppressed: shown[:suppressed], **shown_result(period[:result], shown[:suppressed]) }
          end
          { key: definition.key, epoch: srm[:epoch], status: srm[:status], alarm_p: SRM::ALARM,
            minimum: StandardFlags.config.srm_minimum, periods: periods }
        end
      end
    end

    class SetWeights < OperationTool
      tool_name "set_weights"
      description "Change an experiment's variant weights (basis points summing to 10000), keeping its variant set. " \
                  "Units already exposed keep their variant; the change starts a new period for the sample ratio check. Needs flags:ramp."
      operation Operations::SetWeights
      arguments({ weights: { type: "object", description: "{ variant => basis points }, naming exactly the split's variants" } },
                required: %w[weights])

      private

      def operation_args(args) = { weights: args["weights"] }
    end

    class Restart < OperationTool
      tool_name "restart"
      description "Restart a paused or stopped experiment. Without fresh it keeps the exposure epoch, so exposed units get " \
                  "their variant again; fresh: true starts a new epoch with a new salt, hashing every unit afresh."
      operation Operations::Restart
      arguments({ fresh: { type: "boolean", description: "Start a new exposure epoch and salt (default false)" } })

      private

      def operation_args(args) = args.key?("fresh") ? { fresh: args["fresh"] } : {}
    end
  end
end
