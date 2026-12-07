require "time"

module StandardFlags
  # Readout hooks over the exposure ledger, for an app's own analysis
  # (funnel joins, significance screens) and for the gem's operator
  # surfaces. Readouts belong to the app; the gem supplies the exposures,
  # exact counts, a sample ratio check, and `config.count_filter`, which it
  # applies wherever it shows counts itself.
  module Exposures
    module_function

    # The flag's exposures in an epoch (the rule's current one by default;
    # every epoch with `epoch: nil`): an ActiveRecord relation with the
    # ActiveRecord store (join it to your funnel on `unit_key`), an Array
    # of Runtime::Exposure with the in-memory store.
    def for(key, epoch: :current)
      rule = stored_rule!(key)
      Runtime.store.exposure_scope(rule.id, epoch == :current ? rule.exposure_epoch : epoch)
    end

    # `{ value => count }` of the flag's exposures in an epoch (current by
    # default), exposed at or after `since` and before `before` when given
    # (a stage, or a period of the weight history). Counted from the ledger,
    # so exact; `exposure_counts` on the rule row is the derived total.
    # Empty when the flag has no stored rule. Unfiltered: show it through
    # `filter`.
    def counts(key, epoch: :current, since: nil, before: nil)
      rule = stored_rule(key)
      return {} unless rule

      Runtime.store.count_exposures(rule.id, epoch: epoch == :current ? rule.exposure_epoch : epoch, since: since, before: before)
    end

    # `{ flag key => value }` the unit was exposed to, in each flag's
    # current epoch, whatever its rule's status: what to stamp a conversion
    # with. Values are Ruby values (true/false, a mode Symbol, a variant
    # String); a stored value the flag can no longer take is left out. One
    # store read.
    def exposed_values(unit:, unit_key:, registry: StandardFlags.registry)
      unit = unit.to_sym
      rules = Runtime.store.load.rules.select do |rule|
        definition = registry[rule.key]
        !rule.id.nil? && definition&.logs_exposures? && definition.unit == unit
      end
      return {} if rules.empty? || unit_key.nil?

      by_id = rules.to_h { |rule| [ rule.id, rule ] }
      Runtime.store.exposures(unit, [ unit_key.to_s ], by_id.keys).each_with_object({}) do |exposure, found|
        rule = by_id[exposure.rule_id]
        next unless exposure.epoch == rule.exposure_epoch

        value = registry[rule.key].value_from_wire(exposure.value)
        found[rule.key] = value unless value.equal?(Parser::INVALID)
      end
    end

    # The sample ratio check of an epoch (current by default): one entry per
    # period of its weight history, each counting the exposures made while
    # those weights served, against them (SRM.test). `status` is the latest
    # period's. A rule without a history is one period, against its current
    # weights. Unfiltered.
    def srm(key, epoch: :current, minimum: StandardFlags.config.srm_minimum)
      rule = stored_rule!(key)
      epoch = rule.exposure_epoch if epoch == :current
      periods = weight_periods(rule, epoch).map do |period|
        counts = Runtime.store.count_exposures(rule.id, epoch: epoch, since: period[:since], before: period[:until])
        period.merge(counts: counts, result: SRM.test(counts, period[:weights], minimum: minimum))
      end
      { key: rule.key, epoch: epoch, periods: periods, status: periods.last&.dig(:result)&.status }
    end

    # `{ counts:, suppressed: }`: `counts` as `config.count_filter` lets it
    # be shown (`{ value => Integer or nil }`), and whether it changed or
    # suppressed any cell (so a total, or a test statistic, would give it
    # away). A filter that raises, or returns something else than a Hash,
    # suppresses every cell, reported once.
    def filter(key, counts)
      hook = StandardFlags.config.count_filter
      return { counts: counts, suppressed: false } if hook.nil?

      shown = hook.call(counts.dup, key: key.to_sym)
      raise TypeError, "count_filter returned #{shown.class}, not a Hash" unless shown.is_a?(Hash)

      filtered = counts.keys.to_h { |value| [ value, shown[value].is_a?(Integer) ? shown[value] : nil ] }
      { counts: filtered, suppressed: filtered.any? { |value, count| count != counts[value] } }
    rescue StandardError => e
      Reporting.once(:count_filter, e.class.name) { Reporting.report(Error.new("count_filter failed: #{e.class}"), flag: key.to_s) }
      { counts: counts.keys.to_h { |value| [ value, nil ] }, suppressed: true }
    end

    # `[{ since:, until:, weights: }, ...]` for an epoch: the history's
    # periods (each until the next one starts), or one period with the
    # rule's current weights when it has no history.
    def weight_periods(rule, epoch)
      entries = rule.weight_periods(epoch)
      if entries.empty?
        return [] if rule.weights.empty?

        return [ { since: nil, until: nil, weights: rule.weights.to_h } ]
      end

      starts = entries.map { |entry| Time.iso8601(entry["since"]) }
      entries.each_with_index.map do |entry, i|
        { since: starts[i], until: starts[i + 1], weights: entry["weights"].to_h }
      end
    end

    def stored_rule(key)
      Runtime.store.load.rules.find { |rule| rule.key == key.to_sym }
    end

    def stored_rule!(key)
      stored_rule(key) || raise(ArgumentError, "no stored rule for :#{key}")
    end
  end
end
