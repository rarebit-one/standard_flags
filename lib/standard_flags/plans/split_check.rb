module StandardFlags
  module Plans
    # The per-stage sample ratio check the tick adds for a plan on a flag
    # that logs exposures (`log_exposure: true`), unless the template says
    # `srm: false`. It asks whether the units first seen during the stage
    # split between the rollout and the rest as the stage's percentage says
    # they should; if not, the counts can't be trusted (logging lost on one
    # side, bots, a broken bucketing path), and the plan holds.
    #
    # Which units: those whose first exposure in the rule's epoch came after
    # the stage settled (the ledger's first_exposed_at, which a later change
    # of value never moves). A unit's bucket is independent of when it first
    # arrives, so among them the share served the rollout value is the
    # stage's percentage, whatever the flag served before. Units seen
    # earlier are left out: their rows hold whatever value they were last
    # served, under any earlier stage. So are units first seen in the
    # stage's first `settle` seconds (the rules refresh interval plus a
    # minute), while processes and units of work that read the rules before
    # the change can still serve the previous percentage.
    #
    #   hits = first-seen units served the rollout value; misses = the rest
    #   share = stage bps / 10,000
    #
    # Sequential.split tests hits against that share, two-sided, at
    # α = 0.001, valid under continuous monitoring. Nothing is tested at
    # 100%, where there is no other side.
    #
    # Nor on a rule with variant weights (a mode split between values):
    # units inside the percentage then get the weights' pick, not the
    # rollout value, and units outside it get the fallthrough or the code
    # default, which may be one of those values, so a served value doesn't
    # say which side of the percentage a unit is on. The check passes and
    # says so; the plan's other guards still run. The same when units
    # outside the percentage are served the rollout value too: the rule's
    # fallthrough value, else the code default (`default:`, or a
    # `platform_default:` for some platform), in the current environment.
    #
    # The counts come from the store's `first_seen_counts`, which needs the
    # first-seen migration; until it has run, the check passes and says so.
    #
    # The test runs on the raw counts. What the verdict shows goes through
    # `config.count_filter`, as the readouts do (Exposures.filter): the
    # table is every value the flag declares (so a zero is a cell too) and
    # any other the ledger holds. When the filter suppresses or changes any
    # cell, or raises, the verdict keeps its status, e-value and boundary
    # but carries no counts, and its detail no counts or percentages; the
    # verdict is what reaches the audit evidence, halt_reason (and from
    # there health warnings, list_plans and the Plans::Halted report).
    class SplitCheck
      NAME = :split
      ALPHA = 0.001
      STRENGTH = 100

      def self.applies?(template, run, registry)
        skip_reason(template, run, registry).nil?
      end

      # Why the split check doesn't run on this plan, or nil when it does.
      # Kept in a transition's evidence, so a plan without one says so.
      def self.skip_reason(template, run, registry)
        return "off (srm: false)" unless template.srm
        return "not applicable: an app record has no exposure ledger" unless run.flag?
        return "not applicable: :#{run.target_key} doesn't log exposures" unless registry[run.target_key.to_sym]&.log_exposure
        return "not applicable: the exposure ledger isn't there" unless Runtime.exposures?

        nil
      end

      def initialize(run)
        @run = run
      end

      # Seconds after a stage starts before its first-seen units count: the
      # window a weight period's sample ratio check waits out too.
      def self.settle
        Exposures.settle
      end

      def name = NAME

      def check(stage)
        bps = @run.stage_bps
        return verdict(:pass, nil, "nothing to compare at #{Plans.percent(bps)}") if bps >= Bucket::BUCKETS

        rule = stage.target.rule
        if rule&.weights&.any?
          return verdict(:pass, nil, "not applicable: the rule splits its percentage by variant weights, so a served value " \
                                     "doesn't say whether a unit is in it")
        end

        rollout = rule && (rule.rollout_value || (Runtime.wire(true) if stage.target.registry[stage.target.key]&.boolean?))
        return verdict(:pass, nil, "the rule has no rollout value to count") unless rollout

        if (source = outside_rollout(rule, rollout, stage.target))
          return verdict(:pass, nil, "not applicable: units outside the percentage are served #{rollout} too (#{source}), so a " \
                                     "served value doesn't say whether a unit is in it")
        end

        since = stage.started_at + self.class.settle
        counts = Runtime.store.first_seen_counts(rule_id: rule.id, epoch: rule.exposure_epoch, since: since)
        return verdict(:pass, nil, "the exposure ledger doesn't record first exposures (run the migrations generator)") unless counts

        test(counts, rollout, bps.fdiv(Bucket::BUCKETS), stage.target)
      end

      private

      def test(counts, rollout, share, target)
        hits = counts.fetch(rollout, 0)
        misses = counts.sum { |value, units| value == rollout ? 0 : units }
        log_lr = Sequential.split(hits: hits, misses: misses, q0: share, strength: STRENGTH)
        status = log_lr >= Sequential.boundary(ALPHA) ? :srm : :pass
        e_value = Math.exp(log_lr.clamp(-700, 700))
        statistic = { e_value: e_value.round(4), boundary: 1 / ALPHA }
        tested = "e-value #{format('%.3g', e_value)} (halts at #{format('%g', 1 / ALPHA)})"
        if hidden?(counts, rollout, target)
          return verdict(status, nil, "units first seen in this stage, served #{rollout} or not (counts hidden by " \
                                      "config.count_filter): #{tested}", statistic)
        end

        total = hits + misses
        observed = total.zero? ? "none yet" : format("%.2f%%", 100.0 * hits / total)
        verdict(status, { hits: hits, misses: misses },
                "#{hits} of #{total} units first seen in this stage were served #{rollout} (#{observed}, expected " \
                "#{format('%.2f%%', share * 100)}): #{tested}", statistic)
      end

      # What serves units outside the percentage the rollout value, or nil:
      # the fallthrough value, else the code default for a client on no
      # platform or on one `platform_default:` names.
      def outside_rollout(rule, rollout, target)
        return (rule.fallthrough_value == rollout ? "its fallthrough value" : nil) if rule.fallthrough_value

        definition = target.registry[target.key]
        return nil unless definition

        env = target.registry.current_env
        [ nil, *Array(definition.platform_default&.keys) ].each do |platform|
          next unless Runtime.wire(definition.default_for(env, platform)) == rollout

          return platform ? "its code default for #{platform}" : "its code default"
        end
        nil
      end

      def hidden?(counts, rollout, target)
        declared = target.registry[target.key]&.allowed_values.to_a.map { |value| Runtime.wire(value) }
        table = (declared | [ rollout ] | counts.keys).to_h { |value| [ value, counts.fetch(value, 0) ] }
        Exposures.filter(target.key, table)[:suppressed]
      end

      def verdict(status, counts, detail, statistic = nil)
        Verdict.new(guard: NAME, status: status, counts: counts, detail: detail, sequential: true, statistic: statistic)
      end
    end
  end
end
