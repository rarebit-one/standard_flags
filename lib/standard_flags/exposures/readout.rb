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
    #
    # `exposed_at` is a unit's first exposure on a sticky flag (every
    # experiment, by default). A `sticky: false` flag's row moves to the
    # time of its latest change of value, so a window counts the units first
    # seen, or served a different value, in it.
    def counts(key, epoch: :current, since: nil, before: nil)
      rule = stored_rule(key)
      return {} unless rule

      Runtime.store.count_exposures(rule.id, epoch: epoch == :current ? rule.exposure_epoch : epoch, since: since, before: before)
    end

    # `{ flag key => value }` the unit was exposed to, in each flag's
    # current epoch, whatever its rule's status: what to stamp a conversion
    # with. Values are Ruby values (true/false, a mode Symbol, a variant
    # String); a stored value the flag can no longer take is left out. One
    # store read (the rules come from the process cache).
    def exposed_values(unit:, unit_key:, registry: StandardFlags.registry)
      unit = unit.to_sym
      rules = Runtime.snapshot.rules.values.select do |rule|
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
    # period of its weight history, each counting the units first exposed
    # while those weights served, against them (SRM.test). `status` is the
    # latest period's.
    #
    # Each period after the epoch's first starts counting `settle` seconds
    # after its weights changed (`counted_since`): until then, processes
    # whose cached rules (config.refresh_interval) or unit of work predate
    # the change still serve the old split, and a claim waiting on the rule
    # row commits after it. Leaving units out by arrival time doesn't bias
    # the split, since a unit's bucket doesn't depend on when it arrives. A
    # job that pins its rules for longer than that can still count against
    # the wrong weights. A unit is counted by its first exposure in the
    # epoch (first_exposed_at, from the first-seen migration; rows from
    # before it aren't counted), or by exposed_at on a store without it.
    #
    # A period is left untested (`known: false`, status :unknown_weights)
    # when what served it isn't known: weights set before the history was
    # kept, or a store without the history (`history: false`), whose whole
    # epoch is one such period. A sticky: false flag's periods are all
    # :untestable once its weights change in the epoch: its returning units
    # are hashed again, and their rows move to the period that last changed
    # their value (see `counts`), so no period's counts follow its weights.
    # A `log_exposure:` flag's periods are all :untestable too: its ledger
    # also holds the units outside its split (outside the percentage, or
    # failing its conditions), with whatever fallthrough or default each was
    # served, and no weights describe their share. Unfiltered.
    def srm(key, epoch: :current, minimum: StandardFlags.config.srm_minimum, registry: StandardFlags.registry)
      rule = stored_rule!(key)
      srm_for(rule, registry[rule.key], epoch: epoch, minimum: minimum)
    end

    # `srm` for a rule already read. @api private
    def srm_for(rule, definition, epoch: :current, minimum: StandardFlags.config.srm_minimum)
      epoch = rule.exposure_epoch if epoch == :current
      history = Runtime.store.experiment_columns?
      periods = weight_periods(with_history(rule), epoch, history: history)
      untestable = definition && (!definition.experiment? || (periods.size > 1 && !definition.sticky?))
      periods = periods.map do |period|
        counts = period_counts(rule, epoch, period[:counted_since], period[:until])
        result = if !period[:known] then SRM.untested(counts, :unknown_weights)
        elsif untestable then SRM.untested(counts, :untestable)
        else SRM.test(counts, period[:weights], minimum: minimum)
        end
        period.merge(counts: counts, result: result)
      end
      { key: rule.key, epoch: epoch, periods: periods, status: periods.last&.dig(:result)&.status, history: history }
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

    # `filter` over every count table one surface shows together (an
    # epoch's totals and each of its periods, say), plus any `hidden` ones
    # it doesn't show but that follow from those by subtraction. A value
    # the filter suppresses or changes in any table is hidden (nil) in all
    # of them, so no difference of printed counts can give it back; and
    # `suppressed` is true for the whole surface, so it shows no totals or
    # statistics either. Returns `{ tables: [shown, ...], suppressed: }`,
    # one shown table per given one (not the hidden).
    def filter_tables(key, tables, hidden: [])
      results = (tables + hidden).map { |counts| [ counts, filter(key, counts) ] }
      masked = results.flat_map { |counts, result| counts.keys.reject { |value| result[:counts][value] == counts[value] } }.uniq
      shown = tables.map { |counts| counts.to_h { |value, count| [ value, masked.include?(value) ? nil : count ] } }
      { tables: shown, suppressed: results.any? { |_, result| result[:suppressed] } }
    end

    # Seconds after a change of weights before a period's units count: the
    # rules refresh interval plus a minute (as a plan's split check waits
    # out a stage's start).
    def settle
      StandardFlags.config.refresh_interval.to_f + 60
    end

    # `[{ since:, counted_since:, until:, weights:, known: }, ...]` for an
    # epoch: the history's periods, each until the next one starts, and
    # counted from `settle` seconds after it starts (the epoch's first
    # period from its start: no other weights served this epoch before
    # it). A rule with weights but no history for the epoch is one unknown
    # period.
    def weight_periods(rule, epoch, history: true)
      entries = history ? rule.weight_periods(epoch) : []
      if entries.empty?
        return [] if rule.weights.empty?

        return [ { since: nil, counted_since: nil, until: nil, weights: rule.weights.to_h, known: false } ]
      end

      starts = entries.map { |entry| entry["since"] && Time.iso8601(entry["since"]) }
      entries.each_with_index.map do |entry, i|
        counted = starts[i] && (i.zero? ? starts[i] : starts[i] + settle)
        { since: starts[i], counted_since: counted, until: starts[i + 1], weights: entry["weights"].to_h, known: !starts[i].nil? }
      end
    end

    # A period's counts: units first exposed in it, where the store keeps
    # first exposures, else rows exposed in it.
    def period_counts(rule, epoch, since, before)
      Runtime.store.first_seen_counts(rule_id: rule.id, epoch: epoch, since: since, before: before)&.to_h ||
        Runtime.store.count_exposures(rule.id, epoch: epoch, since: since, before: before)
    end

    # The rule with its weight history, which the process cache leaves out.
    def with_history(rule)
      history = Runtime.store.weight_history(rule.id)
      history.empty? ? rule : rule.with(weight_history: history)
    end

    # From the process cache; a rule `config.rule_filter` drops is read
    # from the store.
    def stored_rule(key)
      Runtime.snapshot.rule(key) || Runtime.store.load.rules.find { |rule| rule.key == key.to_sym }
    end

    def stored_rule!(key)
      stored_rule(key) || raise(ArgumentError, "no stored rule for :#{key}")
    end
  end
end
