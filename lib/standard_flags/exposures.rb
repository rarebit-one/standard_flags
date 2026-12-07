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
  # work, so asking twice in a request writes once; the second ask reports
  # `:existing`. A claim that fails
  # serves the flag's fail value with ERROR / GENERAL for the rest of the
  # unit of work, and is reported once per process and error class.
  #
  # @api private
  module Exposures
    CLAIMS_MEMO = :standard_flags_exposure_claims
    # `[LEDGER_MEMO, rule id, unit key]` lists the memo keys (evaluations
    # and claims) that read or recorded that ledger row.
    LEDGER_MEMO = :standard_flags_exposure_ledger
    # `[FAILED_MEMO, rule id, unit key]` holds the fail value once a claim
    # (or the read it needed) failed for that rule and unit in this unit of
    # work.
    FAILED_MEMO = :standard_flags_exposure_failed

    module_function

    # The evaluation `variant` and friends return for a resolution that
    # left a candidate.
    def expose(registry, definition, resolution, memo_key)
      claim(registry, definition, [ [ resolution, memo_key ] ]).first
    end

    # `{ item => Evaluation }` for many units of one flag, in at most four
    # queries: the units' memberships (only when the rule has members or
    # cohorts), their exposures, then, for the units not yet exposed, a lock
    # on the rule row and one claim. A lost race costs one more read.
    #
    # Each item is a Context or a Hash of actors (used as given, as `for:`
    # takes them), or the flag's unit's actor, a record or a key (read as
    # `for: { unit => item }`).
    def evaluations(registry, key, units)
      units = Array(units)
      definition = registry[key.to_sym]
      return units.to_h { |unit| [ unit, Evaluator.evaluate(registry, key, Context.empty) ] } unless definition

      Memo.open do
        contexts = units.to_h { |unit| [ unit, context_for(definition, unit) ] }
        preload(registry, definition, contexts.values)
        pending = []
        found = contexts.to_h do |unit, context|
          memo_key, resolution = Evaluator.resolution(registry, definition, context)
          pending << [ unit, resolution, memo_key ] if resolution.candidate
          [ unit, resolution.evaluation ]
        end
        claimed = claim(registry, definition, pending.map { |_, resolution, memo_key| [ resolution, memo_key ] })
        pending.each_with_index { |(unit, _, _), index| found[unit] = claimed[index] }
        found.each { |unit, evaluation| observed(definition, contexts[unit], evaluation) }
      end
    end

    # What Evaluator.evaluate does after each read: compat counts and the
    # sampled evaluate event.
    def observed(definition, context, evaluation)
      Runtime.track_compat(definition, context) if definition.compat_window?
      Evaluator.sample(evaluation)
    end

    # Claims a batch of resolutions of one flag (so one rule and epoch) and
    # returns their evaluations, in order.
    def claim(registry, definition, pending)
      results = Array.new(pending.size)
      Batch.new(registry, definition, pending, results).run(groups(pending))
      results
    end

    # `[[claim memo key, [pending indexes]], ...]` in ask order. Per unit
    # key, an index joins the unit's previous group only when it asks for
    # the same value as that group; a value that recurs after a different
    # one starts a new group, so each transition is kept in order.
    def groups(pending)
      last = {}
      pending.each_index.with_object([]) do |index, groups|
        candidate = pending[index].first.candidate
        key = claim_key(candidate)
        group = last[candidate.unit_key]
        if group && group.first == key
          group.last << index
        else
          groups << (last[candidate.unit_key] = [ key, [ index ] ])
        end
      end
    end

    # Records that `memo_key` depends on the ledger row `pair` (`[rule id,
    # unit key]`), for `invalidate`. A no-op for nil, or outside a unit of
    # work.
    def index(pair, memo_key)
      return if pair.nil? || !Memo.active?

      Memo.fetch([ LEDGER_MEMO, *pair ]) { [] } << memo_key
    end

    # Coherence is per unit, not per context: whenever this process changes
    # (or learns another writer's) ledger row for a rule and unit key, every
    # memoised evaluation and claim that read or recorded that row is
    # dropped, whichever context it was for. The next read evaluates again
    # against the exposure memo, which is kept up to date.
    def invalidate(rule_id, unit_key)
      index_key = [ LEDGER_MEMO, rule_id, unit_key ]
      return unless Memo.key?(index_key)

      Memo.fetch(index_key) { [] }.each { |memo_key| Memo.delete(memo_key) }
      Memo.delete(index_key)
    end

    # Once a claim for a rule and unit fails, every context of that unit
    # serves the fail value for the rest of the unit of work: the memoised
    # answers are dropped, and `adjust` turns each new resolution that
    # depends on the pair into the fail value.
    def fail!(rule_id, unit_key, served)
      invalidate(rule_id, unit_key)
      Memo.write([ FAILED_MEMO, rule_id, unit_key ], served)
    end

    def failed?(rule_id, unit_key)
      Memo.key?([ FAILED_MEMO, rule_id, unit_key ])
    end

    # The resolution as it stands, or the fail value if a claim for its
    # ledger pair failed in this unit of work.
    def adjust(resolution)
      pair = resolution.ledger
      return resolution unless pair && Memo.key?([ FAILED_MEMO, *pair ])

      Evaluator::Resolution.new(evaluation: Memo.fetch([ FAILED_MEMO, *pair ]) { nil }, candidate: nil, ledger: pair)
    end

    # Per unit of work, one claim per rule, epoch, unit key and value.
    def claim_key(candidate)
      [ CLAIMS_MEMO, candidate.rule_id, candidate.epoch, candidate.unit_key, candidate.value ]
    end

    # What `flags:exposures:reconcile` prints: each epoch's counts through
    # `config.count_filter` (a suppressed cell prints as null).
    def render_reconciled(changed)
      return "exposure counts match the ledger" if changed.empty?

      changed.map do |key, before, after|
        "#{key}: #{JSON.generate(filtered_epochs(key, before))} -> #{JSON.generate(filtered_epochs(key, after))}"
      end.join("\n")
    end

    def filtered_epochs(key, by_epoch)
      by_epoch.to_h { |epoch, counts| [ epoch, filter(key, counts.to_h)[:counts] ] }
    end

    # What `flags:exposures:purge` prints.
    def render_purged(deleted)
      return "no exposures to purge (config.exposure_retention unset, or nothing past it)" if deleted.empty?

      deleted.sort.map { |key, count| "#{key}: #{count} exposures deleted" }.join("\n")
    end

    def context_for(definition, unit)
      return Context.wrap(unit) if unit.is_a?(Context) || unit.is_a?(Hash)

      definition.unit ? Context.new(actors: { definition.unit => unit }) : Context.empty
    end

    # Unit keys through each context, as evaluation resolves them, so a
    # unit whose `from:` reads through another object preloads too.
    def preload(registry, definition, contexts)
      return unless definition.unit

      keys = contexts.filter_map do |context|
        Runtime.unit_key(registry, definition, context)
      rescue StandardError
        nil
      end
      Runtime.preload_unit_keys(definition.unit, keys, registry: registry)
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

      # Its pending memo keys hold unit keys: never printed.
      def inspect
        "#<StandardFlags::Exposures::Batch :#{@definition.key} #{@pending.size} pending>"
      end
      alias_method :to_s, :inspect

      def pretty_print(q)
        q.text(inspect)
      end

      # `groups` is `[[claim memo key, [pending indexes]], ...]`, in the
      # order the units were asked for. Two groups for one unit key (two
      # contexts of one unit served different values) go in successive
      # rounds, so each is decided and written after the one before it, as
      # consecutive single reads would be.
      def run(groups)
        rounds(groups).each { |round| run_round(round) }
      end

      private

      def rounds(groups)
        seen = Hash.new(0)
        groups.each_with_object([]) do |group, rounds|
          unit_key = candidate_at(group.last).unit_key
          (rounds[seen[unit_key]] ||= []) << group
          seen[unit_key] += 1
        end
      end

      # The claim memo is checked here, per transition: a write earlier in
      # this batch (or unit of work) may have dropped or written it.
      def run_round(groups)
        writes = []
        groups.each do |key, indexes|
          # A claim for this unit failed earlier in the batch (or unit of
          # work): it fails here too, whatever was resolved before that.
          candidate = candidate_at(indexes)
          next failed(key, indexes) if Exposures.failed?(candidate.rule_id, candidate.unit_key)

          if Memo.key?(key)
            remembered = Memo.fetch(key) { nil }
            indexes.each { |index| @results[index] = remembered }
            next
          end

          resolution, = @pending[indexes.first]
          case standing(candidate)
          when :failed then failed(key, indexes)
          when :existing then settle(key, indexes, resolution.evaluation.with(exposure: :existing))
          else writes << [ key, indexes ]
          end
        end
        write(writes) unless writes.empty?
      end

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
        entries = writes.map { |_, indexes| candidate_at(indexes).then { |c| [ c.unit_key, c.value ] } }
        written = Runtime.store.claim_exposures(rule_id: first.rule_id, epoch: first.epoch, unit: first.unit,
                                                entries: entries, replace: !first.sticky)
        forget_on_rollback(written)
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

      # A claim inside a host transaction is undone if that transaction
      # rolls back, so the unit of work's memo is dropped then too. Not
      # just the claim's entries: anything read inside the transaction
      # after the claim (another context's evaluation, a payload) saw the
      # row, and would report an exposure that isn't there. The next ask
      # claims again.
      def forget_on_rollback(written)
        Runtime.store.after_rollback { Memo.clear! } unless written.empty?
      end

      def claimed(key, indexes, candidate)
        exposure = Runtime::Exposure.new(rule_id: candidate.rule_id, epoch: candidate.epoch, unit: candidate.unit.to_s,
                                         unit_key: candidate.unit_key, value: candidate.value, exposed_at: Time.now.utc)
        Exposures.invalidate(candidate.rule_id, candidate.unit_key)
        Runtime.remember_exposure(exposure)
        Reporting.instrument(:exposure, key: @definition.key, unit: candidate.unit, value: candidate.value, epoch: candidate.epoch)
        evaluation = resolution_at(indexes).evaluation
        # Later asks in this unit of work find the claim this one made.
        settle(key, indexes, evaluation.with(exposure: :fresh), remember: evaluation.with(exposure: :existing))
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

        served = Evaluation.build(@definition, value, reason: Reason::SPLIT, rule_id: resolution_at(indexes).evaluation.rule_id)
        Exposures.invalidate(winner.rule_id, winner.unit_key)
        Runtime.remember_exposure(winner)
        # This group's contexts serve the winner now; any other context of
        # the unit was dropped above and reads it from the exposure memo.
        indexes.each do |index|
          resolution, memo_key = @pending[index]
          adopted = Evaluator::Resolution.new(evaluation: served, ledger: resolution.ledger,
                                              candidate: resolution.candidate.with(value: winner.value, existing: true))
          Memo.write(memo_key, adopted)
          Exposures.index(adopted.ledger, memo_key)
        end
        settle(key, indexes, served.with(exposure: :existing))
      end

      # The fail value for the rest of the unit of work, for every context
      # of the unit, peeks and payloads included.
      def failed(key, indexes)
        served = Evaluation.build(@definition, @definition.fail_value, reason: Reason::ERROR, error_code: ErrorCode::GENERAL)
        candidate = candidate_at(indexes)
        Exposures.fail!(candidate.rule_id, candidate.unit_key, served)
        indexes.each do |index|
          resolution, memo_key = @pending[index]
          Memo.write(memo_key, Evaluator::Resolution.new(evaluation: served, candidate: nil, ledger: resolution.ledger))
          Exposures.index(resolution.ledger, memo_key)
        end
        settle(key, indexes, served)
      end

      # The group's first item gets `evaluation`; the rest, asked after it,
      # get what a later ask would (`remember`), as single reads would.
      def settle(key, indexes, evaluation, remember: evaluation)
        Memo.write(key, remember)
        candidate = candidate_at(indexes)
        Exposures.index([ candidate.rule_id, candidate.unit_key ], key)
        indexes.each_with_index { |index, i| @results[index] = i.zero? ? evaluation : remember }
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
