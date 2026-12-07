module StandardFlags
  module Plans
    # What one guard says about the current stage, at one tick:
    #
    # * :pass  — nothing wrong; the stage may advance once baked and sampled.
    # * :trip  — harm: the plan halts (by default it pauses the target).
    # * :thin  — not enough data to judge yet; the stage doesn't advance, and
    #            holds once it is still thin after twice its bake.
    # * :srm   — the split doesn't match what was served (a sample ratio
    #            mismatch), so the counts can't be trusted; the plan holds.
    # * :error — the guard raised; treated as :thin, and reported.
    #
    # `counts` is what the guard counted (`{ trials:, events: }`, or one such
    # Hash per arm), kept in the audit row of the transition it caused.
    # `sequential` says whether the guard's test stays valid when looked at on
    # every tick; threshold guards are not, and say so.
    VERDICT_STATUSES = %i[pass trip thin srm error].freeze

    Verdict = Data.define(:guard, :status, :counts, :detail, :sequential) do
      def initialize(guard:, status:, counts: nil, detail: nil, sequential: false)
        unless VERDICT_STATUSES.include?(status)
          raise ArgumentError, "verdict status must be one of #{VERDICT_STATUSES.join(', ')}"
        end

        super(guard: guard.to_sym, status: status, counts: counts, detail: detail, sequential: sequential)
      end

      VERDICT_STATUSES.each { |name| define_method(:"#{name}?") { status == name } }

      def to_h
        { guard: guard, status: status, counts: counts, detail: detail, sequential: sequential }.compact
      end
    end

    # A guard over a rate: `counts` (called with the Stage) returns
    # `{ trials:, events: }`, and the guard trips when at least `min_trials`
    # trials have been counted and `events / trials` is above `max_rate`.
    # Fewer trials is :thin.
    #
    #   { name: :failure_rate, max_rate: 0.05, min_trials: 50,
    #     counts: ->(stage) { { trials: Install.since(stage.started_at).count,
    #                           events: Install.failed.since(stage.started_at).count } } }
    #
    # A threshold looked at on every tick raises more false alarms than its
    # rate suggests, so its verdicts carry `sequential: false`. Sequential
    # guards are any object with `name` and `check(stage)` returning a
    # Verdict; the plan treats them all alike.
    class ThresholdGuard
      attr_reader :name, :max_rate, :min_trials

      def initialize(name:, counts:, max_rate:, min_trials: 1)
        @name = name.to_s.to_sym
        raise DefinitionError, "a guard needs a name" if name.to_s.strip.empty?
        raise DefinitionError, "guard :#{@name} counts: must respond to call(stage)" unless counts.respond_to?(:call)
        unless max_rate.is_a?(Numeric) && max_rate >= 0 && max_rate < 1
          raise DefinitionError, "guard :#{@name} max_rate: must be a number from 0 up to (not including) 1"
        end
        raise DefinitionError, "guard :#{@name} min_trials: must be a positive Integer" unless min_trials.is_a?(Integer) && min_trials.positive?

        @counts = counts
        @max_rate = max_rate
        @min_trials = min_trials
        freeze
      end

      def check(stage)
        counts = Plans.counts!(@counts.call(stage), "guard :#{name}")
        trials, events = counts.values_at(:trials, :events)
        if trials < min_trials
          return verdict(:thin, counts, "#{trials} of #{min_trials} trials")
        end

        rate = events.fdiv(trials)
        status = rate > max_rate ? :trip : :pass
        verdict(status, counts, "#{events}/#{trials} = #{percent(rate)} (ceiling #{percent(max_rate)})")
      end

      private

      def verdict(status, counts, detail)
        Verdict.new(guard: name, status: status, counts: counts, detail: detail, sequential: false)
      end

      def percent(rate)
        format("%.2f%%", rate * 100)
      end
    end
  end
end
