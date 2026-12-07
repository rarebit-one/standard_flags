require "json"

module StandardFlags
  # The exposure ledger's read path: recording which units a running rule's
  # split served, and what.
  #
  # Experiments record every unit their split decides, and are sticky: a
  # unit keeps the value its first exposure recorded (the ledger is read
  # before the unit is hashed; see Runtime::Resolver). A flag or mode
  # declared `log_exposure: true` records its units too, including those
  # outside the percentage, but is never sticky: a unit's row changes only
  # when the value it is served changes.
  #
  # Only asking records: `variant`, `evaluate`, `on?`, `mode`, the
  # OpenFeature provider and `variants`. `peek`, payload and OFREP builds,
  # snapshots and operator tools read the ledger (so they answer the same)
  # but never write it. Nothing is recorded for an ENV pin, a test
  # override, a stopped, paused or draft rule, a static rule, a membership,
  # cohort or segment match, or a context without the unit's key.
  #
  # A claim is one statement: insert the unit's row unless one exists (the
  # first writer wins; a loser reads the winner's value back and serves it)
  # and bump the rule's exposure counts. Claims are memoised per unit of
  # work, so asking twice in a request writes once. A claim that fails
  # serves the flag's fail value with ERROR / GENERAL for the rest of the
  # unit of work, and is reported once per process and error class.
  #
  # @api private
  module Exposures
    CLAIMS_MEMO = :standard_flags_exposure_claims

    module_function

    # The evaluation `variant` and friends return for a resolution that
    # left a candidate.
    def expose(registry, definition, resolution, memo_key)
      claim(registry, definition, [ [ resolution, memo_key ] ]).first
    end

    # `{ unit => Evaluation }` for many units of one flag (records or keys
    # of its unit, as `preload` takes), in at most three queries: the
    # units' memberships (only when the rule has members or cohorts), their
    # exposures, and one claim for every unit not yet exposed. A lost race
    # costs one more read.
    def evaluations(registry, key, units)
      units = Array(units)
      definition = registry[key.to_sym]
      return units.to_h { |unit| [ unit, Evaluator.evaluate(registry, key, Context.empty) ] } unless definition

      Memo.open do
        contexts = units.to_h { |unit| [ unit, context_for(definition, unit) ] }
        preload(registry, definition, units)
        pending = []
        found = contexts.to_h do |unit, context|
          memo_key, resolution = Evaluator.resolution(registry, definition, context)
          pending << [ unit, resolution, memo_key ] if resolution.candidate
          [ unit, resolution.evaluation ]
        end
        claimed = claim(registry, definition, pending.map { |_, resolution, memo_key| [ resolution, memo_key ] })
        pending.each_with_index { |(unit, _, _), index| found[unit] = claimed[index] }
        found
      end
    end

    # Claims a batch of resolutions of one flag (so one rule and epoch) and
    # returns their evaluations, in order.
    def claim(registry, definition, pending)
      groups = pending.each_index.group_by { |index| claim_key(pending[index].first.candidate) }
      results = Array.new(pending.size)
      fresh = groups.filter_map do |key, indexes|
        if Memo.key?(key)
          indexes.each { |index| results[index] = Memo.fetch(key) { nil } }
          next
        end

        [ key, indexes ]
      end
      Batch.new(registry, definition, pending, results).run(fresh)
      results
    end

    # Per unit of work, one claim per rule, epoch, unit key and value.
    def claim_key(candidate)
      [ CLAIMS_MEMO, candidate.rule_id, candidate.epoch, candidate.unit_key, candidate.value ]
    end

    # What `flags:exposures:reconcile` prints.
    def render_reconciled(changed)
      return "exposure counts match the ledger" if changed.empty?

      changed.map { |key, before, after| "#{key}: #{JSON.generate(before)} -> #{JSON.generate(after)}" }.join("\n")
    end

    # What `flags:exposures:purge` prints.
    def render_purged(deleted)
      return "no exposures to purge (config.exposure_retention unset, or nothing past it)" if deleted.empty?

      deleted.sort.map { |key, count| "#{key}: #{count} exposures deleted" }.join("\n")
    end

    def context_for(definition, unit)
      definition.unit ? Context.new(actors: { definition.unit => unit }) : Context.empty
    end

    def preload(registry, definition, units)
      return unless definition.unit

      Runtime.preload(definition.unit, units, registry: registry)
      declared = registry.units[definition.unit]
      keys = units.filter_map do |unit|
        declared.key_for(unit)
      rescue StandardError
        nil
      end
      Runtime.preload_exposures(registry, definition.unit, keys)
    end

    # One claim of several units of one rule and epoch.
    class Batch
      def initialize(registry, definition, pending, results)
        @registry = registry
        @definition = definition
        @pending = pending
        @results = results
      end

      # `groups` is `[[claim memo key, [pending indexes]], ...]`.
      def run(groups)
        writes = []
        groups.each do |key, indexes|
          resolution, = @pending[indexes.first]
          candidate = resolution.candidate
          case standing(candidate)
          when :failed then failed(key, indexes)
          when :existing then settle(key, indexes, resolution.evaluation.with(exposure: :existing))
          else writes << [ key, indexes ]
          end
        end
        write(writes) unless writes.empty?
      end

      private

      # :existing when the ledger already holds this exposure, :failed when
      # a non-sticky flag's row couldn't be read, else nil (write it).
      def standing(candidate)
        return :existing if candidate.existing
        return if candidate.sticky

        found = Runtime.exposures_of(@registry, candidate.unit, candidate.unit_key)
        return :failed if found.equal?(Runtime::LOOKUP_FAILED)

        current = found.find { |exposure| exposure.rule_id == candidate.rule_id && exposure.epoch == candidate.epoch }
        :existing if current&.value == candidate.value
      end

      def write(writes)
        first = candidate_at(writes.first.last)
        entries = writes.map { |_, indexes| candidate_at(indexes).then { |c| [ c.unit_key, c.value ] } }.uniq(&:first)
        written = Runtime.store.claim_exposures(rule_id: first.rule_id, epoch: first.epoch, unit: first.unit,
                                                entries: entries, replace: !first.sticky)
        lost = []
        writes.each do |key, indexes|
          candidate = candidate_at(indexes)
          if written[candidate.unit_key] == candidate.value
            claimed(key, indexes, candidate)
          elsif candidate.sticky
            lost << [ key, indexes ]
          else
            settle(key, indexes, resolution_at(indexes).evaluation.with(exposure: :existing))
          end
        end
        read_winners(lost) unless lost.empty?
      rescue StandardError => e
        Runtime.read_failed(:exposure_write, e)
        writes.each { |key, indexes| failed(key, indexes) unless @results[indexes.first] }
      end

      def claimed(key, indexes, candidate)
        exposure = Runtime::Exposure.new(rule_id: candidate.rule_id, epoch: candidate.epoch, unit: candidate.unit.to_s,
                                         unit_key: candidate.unit_key, value: candidate.value, exposed_at: Time.now.utc)
        Runtime.remember_exposure(exposure)
        Reporting.instrument(:exposure, key: @definition.key, unit: candidate.unit, value: candidate.value, epoch: candidate.epoch)
        settle(key, indexes, resolution_at(indexes).evaluation.with(exposure: :fresh))
      end

      # Another writer claimed these units first: serve what it recorded.
      def read_winners(lost)
        first = candidate_at(lost.first.last)
        keys = lost.map { |_, indexes| candidate_at(indexes).unit_key }.uniq
        rows = Runtime.store.exposures(first.unit, keys, [ first.rule_id ])
                      .select { |exposure| exposure.epoch == first.epoch }.to_h { |exposure| [ exposure.unit_key, exposure ] }
        lost.each do |key, indexes|
          winner = rows[candidate_at(indexes).unit_key]
          winner ? won_by(key, indexes, winner) : failed(key, indexes)
        end
      end

      def won_by(key, indexes, winner)
        value = @definition.value_from_wire(winner.value)
        return failed(key, indexes) if value.equal?(Parser::INVALID)

        resolution, memo_key = @pending[indexes.first]
        served = Evaluation.build(@definition, value, reason: Reason::SPLIT, rule_id: resolution.evaluation.rule_id)
        Runtime.remember_exposure(winner)
        Memo.write(memo_key, Evaluator::Resolution.new(served, resolution.candidate.with(value: winner.value, existing: true)))
        settle(key, indexes, served.with(exposure: :existing))
      end

      # The fail value for the rest of the unit of work, peeks included.
      def failed(key, indexes)
        served = Evaluation.build(@definition, @definition.fail_value, reason: Reason::ERROR, error_code: ErrorCode::GENERAL)
        indexes.each { |index| Memo.write(@pending[index][1], Evaluator::Resolution.new(served, nil)) }
        settle(key, indexes, served)
      end

      def settle(key, indexes, evaluation)
        Memo.write(key, evaluation)
        indexes.each { |index| @results[index] = evaluation }
      end

      def resolution_at(indexes)
        @pending[indexes.first].first
      end

      def candidate_at(indexes)
        resolution_at(indexes).candidate
      end
    end
  end
end
