module StandardFlags
  module MCP
    # Shared by the experiment read tools: the flag must record exposures,
    # and every count goes out through `config.count_filter`. Both tools
    # filter the same tables together (the epoch's totals, each period's
    # counts, and the exposures outside every period, which a difference
    # would show), so a value hidden in one is hidden in all, on either
    # tool. When any cell is suppressed (or changed), totals, expected
    # counts and test statistics are left out too, and a status that
    # follows from the counts alone (thin, or a weight-0 variant exposed)
    # shows as "suppressed".
    module ExperimentReads
      NO_HISTORY = "the store keeps no weight history, so the split that served these exposures isn't known; " \
                   "run bin/rails g standard_flags:migrations and migrate".freeze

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

      # Everything either tool shows for one epoch: the SRM periods, the
      # epoch's counts, and the filtered tables.
      def experiment_view(definition, rule, epoch)
        srm = Exposures.srm_for(rule, definition, epoch: epoch)
        counts = Runtime.store.count_exposures(rule.id, epoch: srm[:epoch])
        periods = srm[:periods].map { |period| period[:counts] }
        outside = counts.to_h { |value, count| [ value, count - periods.sum { |period| period.fetch(value, 0) } ] }
                        .select { |_, count| count.positive? }
        shown = Exposures.filter_tables(definition.key, [ counts, *periods ], hidden: outside.empty? ? [] : [ outside ])
        { srm: srm, counts: counts, shown: shown[:tables].first, shown_periods: shown[:tables].drop(1), suppressed: shown[:suppressed] }
      end

      def shown_counts(view)
        shown = { counts: view[:shown], suppressed: view[:suppressed] }
        view[:suppressed] ? shown : shown.merge(total: view[:counts].values.sum)
      end

      def shown_status(result, suppressed)
        return result.status unless suppressed
        return :suppressed if result.status == :thin || (result.status == :mismatch && result.p.nil?)

        result.status
      end

      def shown_result(result, suppressed)
        shown = { status: shown_status(result, suppressed), df: result.df }
        return shown if suppressed || result.df.nil?

        shown.merge(total: result.total, chi2: result.chi2&.round(4), p: result.p,
                    expected: result.expected.transform_values { |count| count.round(2) })
      end

      # What experiment_srm returns.
      def srm_detail(definition, view)
        srm = view[:srm]
        periods = srm[:periods].each_with_index.map do |period, i|
          { since: period[:since], counted_since: period[:counted_since], until: period[:until], weights: period[:weights],
            known: period[:known], counts: view[:shown_periods][i], suppressed: view[:suppressed],
            **shown_result(period[:result], view[:suppressed]) }
        end
        status = srm[:periods].last && shown_status(srm[:periods].last[:result], view[:suppressed])
        detail = { key: definition.key, epoch: srm[:epoch], status: status, alarm_p: SRM::ALARM,
                   minimum: StandardFlags.config.srm_minimum, periods: periods }
        srm[:history] ? detail : detail.merge(note: NO_HISTORY)
      end

      def stored_rule_for!(definition)
        rule_for(definition.key) || raise(ToolError.new(:invalid_arguments, "no stored rule for :#{definition.key}"))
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
    # current epoch, and its sample ratio status. With `detail: true` it
    # adds what experiment_srm returns for the current epoch, as
    # `srm_detail`, from the same reads.
    class ExperimentStatus < Tool
      include ExperimentReads

      tool_name "experiment_status"
      description "Show an experiment: rule status, exposure epoch, weights and weight history, description, exposure " \
                  "counts per variant in the current epoch (through config.count_filter) and its sample ratio check."
      schema({ key: { type: "string", description: "The flag key" },
               detail: { type: "boolean", description: "Also return the per-period sample ratio check (as experiment_srm)" } },
             required: %w[key])

      private

      def perform(args)
        definition = experiment_definition!(args["key"])
        ledger!
        rule = rule_for(definition.key)
        base = { key: definition.key, kind: definition.kind, sticky: definition.sticky?, unit: definition.unit,
                 values: definition.allowed_values.map { |value| Runtime.wire(value) }, rule: rule_state(rule) }
        return base.merge(epoch: nil, counts: {}, suppressed: false, srm: nil) unless rule

        read_store do
          view = experiment_view(definition, rule, rule.exposure_epoch)
          status = base.merge(epoch: rule.exposure_epoch, description: rule.description, weights: rule.weights.to_h,
                              weight_history: view[:srm][:periods].map { |period| period.slice(:since, :weights, :known) },
                              **shown_counts(view), srm: srm_summary(view))
          args["detail"] == true ? status.merge(srm_detail: srm_detail(definition, view)) : status
        end
      end

      # The latest period's status; its p-value only when nothing on the
      # surface is suppressed.
      def srm_summary(view)
        latest = view[:srm][:periods].last
        return nil unless latest

        summary = { status: shown_status(latest[:result], view[:suppressed]), periods: view[:srm][:periods].size,
                    minimum: StandardFlags.config.srm_minimum, p: (latest[:result].p unless view[:suppressed]) }
        view[:srm][:history] ? summary : summary.merge(note: NO_HISTORY)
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
          rule = stored_rule_for!(definition)
          srm_detail(definition, experiment_view(definition, rule, args.fetch("epoch", :current)))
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
                  "their variant again; fresh: true starts a new epoch with a new salt, hashing every unit afresh, and may " \
                  "set a new split (weights). A flag that declares bucketing: can't restart fresh, nor can a flag a running or " \
                  "halted rollout plan targets; under a halted plan no restart goes through (resume or cancel the plan)."
      operation Operations::Restart
      arguments({ fresh: { type: "boolean", description: "Start a new exposure epoch and salt (default false)" },
                  weights: { type: "object", description: "With fresh: the new epoch's { variant => basis points }" } })

      private

      def operation_args(args) = args.slice("fresh", "weights").transform_keys(&:to_sym)
    end
  end
end
