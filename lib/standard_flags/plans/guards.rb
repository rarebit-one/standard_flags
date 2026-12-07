module StandardFlags
  module Plans
    VERDICT_STATUSES = %i[pass trip thin srm error].freeze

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
    # every tick; threshold guards are not, and say so. `statistic` is a
    # sequential guard's `{ e_value:, boundary: }` (the mixture likelihood
    # ratio and the 1/α it trips at).
    Verdict = Data.define(:guard, :status, :counts, :detail, :sequential, :statistic) do
      def initialize(guard:, status:, counts: nil, detail: nil, sequential: false, statistic: nil)
        unless VERDICT_STATUSES.include?(status)
          raise ArgumentError, "verdict status must be one of #{VERDICT_STATUSES.join(', ')}"
        end

        super(guard: guard.to_sym, status: status, counts: counts, detail: detail, sequential: sequential, statistic: statistic)
      end

      VERDICT_STATUSES.each { |name| define_method(:"#{name}?") { status == name } }

      def to_h
        { guard: guard, status: status, counts: counts, detail: detail, sequential: sequential, statistic: statistic }.compact
      end
    end

    # Shared by the guards: option checks, formatting and the e-value.
    module GuardSupport
      private

      def option!(condition, message)
        raise DefinitionError, "guard :#{name} #{message}" unless condition
      end

      def check_alpha!(alpha)
        option!(alpha.is_a?(Numeric) && alpha.positive? && alpha < 1, "alpha: must be a number between 0 and 1")
      end

      def percent(rate)
        format("%.2f%%", rate * 100)
      end

      def statistic(log_lr, alpha)
        { e_value: Math.exp(log_lr.clamp(-700, 700)).round(4), boundary: (1 / alpha).round(4) }
      end
    end

    # The sequential guard for a rate with a ceiling: `counts` (called with
    # the Stage) returns `{ trials:, events: }`, and the guard trips once the
    # data show, at level `alpha`, that the event rate is above `max_rate`
    # (a one-sided, harm-only test). Valid under continuous monitoring, so
    # looking at every tick never inflates false halts (see Sequential).
    #
    #   { name: :failure_rate, max_rate: 0.05,
    #     counts: ->(stage) { { trials: Install.since(stage.started_at).count,
    #                           events: Install.failed.since(stage.started_at).count } } }
    #
    # `prior_strength:` sets how close to the ceiling the mixture looks for
    # harm (higher: more power against small excesses, less against large).
    # `events` must be events of the counted trials (README: Guards). Fewer
    # than `min_trials` trials (default 1) is :thin; the test is exact at any
    # count, but a pass on few trials says little, so raise it to the sample
    # a stage needs before it may advance.
    class SequentialGuard
      include GuardSupport

      MIN_PRIOR_MASS = 1e-6

      attr_reader :name, :max_rate, :alpha, :prior_strength, :min_trials

      def initialize(name:, counts:, max_rate:, alpha: 0.05, prior_strength: 100, min_trials: 1)
        @name = name.to_s.to_sym
        raise DefinitionError, "a guard needs a name" if name.to_s.strip.empty?

        option!(counts.respond_to?(:call), "counts: must respond to call(stage)")
        option!(max_rate.is_a?(Numeric) && max_rate.positive? && max_rate < 1, "max_rate: must be a number between 0 and 1")
        check_alpha!(alpha)
        option!(prior_strength.is_a?(Numeric) && prior_strength.positive?, "prior_strength: must be a positive number")
        # Below this the mixture's prior has almost no mass above the ceiling
        # and the incomplete beta loses its precision.
        option!(max_rate * prior_strength >= MIN_PRIOR_MASS,
                "max_rate: × prior_strength: must be at least #{MIN_PRIOR_MASS} (raise prior_strength: for a tiny ceiling)")
        option!(min_trials.is_a?(Integer) && min_trials.positive?, "min_trials: must be a positive Integer")
        @counts = counts
        @max_rate = max_rate
        @alpha = alpha
        @prior_strength = prior_strength
        @min_trials = min_trials
        freeze
      end

      def check(stage)
        counts = Plans.counts!(@counts.call(stage), "guard :#{name}")
        trials, events = counts.values_at(:trials, :events)
        return verdict(:thin, counts, "#{trials} of #{min_trials} trials") if trials < min_trials

        log_lr = Sequential.one_sample(events: events, trials: trials, p0: max_rate, strength: prior_strength)
        status = log_lr >= Sequential.boundary(alpha) ? :trip : :pass
        detail = "#{events}/#{trials} = #{percent(events.fdiv(trials))} against a ceiling of #{percent(max_rate)}: " \
                 "e-value #{format('%.3g', Math.exp(log_lr.clamp(-700, 700)))} (halts at #{format('%g', 1 / alpha)})"
        verdict(status, counts, detail, statistic(log_lr, alpha))
      end

      private

      def verdict(status, counts, detail, stats = nil)
        Verdict.new(guard: name, status: status, counts: counts, detail: detail, sequential: true, statistic: stats)
      end
    end

    # The sequential guard against a comparison arm: `counts` returns
    # `{ treatment: { trials:, events: }, control: { trials:, events: } }`,
    # and the guard trips once the data show, at level `alpha`, that the
    # treatment's event rate exceeds the control's by more than
    # `max_increase` (absolute; 0 by default). Harm-only. The test is the
    # normal-mixture SPRT, which is asymptotic: fewer than `min_trials`
    # (default 30) in either arm, or fewer than `min_events` (default 10)
    # across both, is :thin. `prior_scale:` is the size of difference
    # (absolute) the mixture looks for.
    class TwoArmGuard
      include GuardSupport

      ARMS = %i[treatment control].freeze

      attr_reader :name, :max_increase, :alpha, :prior_scale, :min_trials, :min_events

      def initialize(name:, counts:, max_increase: 0, alpha: 0.05, prior_scale: 0.02, min_trials: 30, min_events: 10)
        @name = name.to_s.to_sym
        raise DefinitionError, "a guard needs a name" if name.to_s.strip.empty?

        option!(counts.respond_to?(:call), "counts: must respond to call(stage)")
        option!(max_increase.is_a?(Numeric) && max_increase >= 0 && max_increase < 1, "max_increase: must be a number from 0 up to 1")
        check_alpha!(alpha)
        option!(prior_scale.is_a?(Numeric) && prior_scale.positive?, "prior_scale: must be a positive number")
        option!(min_trials.is_a?(Integer) && min_trials.positive?, "min_trials: must be a positive Integer")
        option!(min_events.is_a?(Integer) && !min_events.negative?, "min_events: must be an Integer, 0 or more")
        @counts = counts
        @max_increase = max_increase
        @alpha = alpha
        @prior_scale = prior_scale
        @min_trials = min_trials
        @min_events = min_events
        freeze
      end

      def check(stage)
        arms = arms!(@counts.call(stage))
        short = ARMS.find { |arm| arms[arm][:trials] < min_trials }
        return verdict(:thin, arms, "#{short} has #{arms[short][:trials]} of #{min_trials} trials") if short

        events = arms.values.sum { |arm| arm[:events] }
        return verdict(:thin, arms, "#{events} of #{min_events} events across both arms") if events < min_events

        log_lr = Sequential.two_arm(treatment: arms[:treatment], control: arms[:control], margin: max_increase, scale: prior_scale)
        status = log_lr >= Sequential.boundary(alpha) ? :trip : :pass
        detail = "treatment #{percent(Sequential.rate(arms[:treatment]))} vs control #{percent(Sequential.rate(arms[:control]))} " \
                 "(allowed increase #{percent(max_increase)}): e-value #{format('%.3g', Math.exp(log_lr.clamp(-700, 700)))} " \
                 "(halts at #{format('%g', 1 / alpha)})"
        verdict(status, arms, detail, statistic(log_lr, alpha))
      end

      private

      def arms!(value)
        raise Error, "guard :#{name} must return { treatment:, control: }, not #{value.class}" unless value.is_a?(Hash)

        hash = value.transform_keys(&:to_sym)
        ARMS.to_h { |arm| [ arm, Plans.counts!(hash[arm], "guard :#{name} #{arm}") ] }
      end

      def verdict(status, arms, detail, stats = nil)
        Verdict.new(guard: name, status: status, counts: arms, detail: detail, sequential: true, statistic: stats)
      end
    end

    # A threshold, for metrics that aren't counts of events (a latency, a
    # queue depth) or, with `test: :threshold`, a rate looked at plainly.
    # Not a sequential test: looked at on every tick it raises more false
    # alarms than its threshold suggests, and its verdicts say so
    # (`sequential: false`).
    #
    # * Over a number: `value:` returns a Numeric (nil while there's nothing
    #   to judge, which is :thin), and the guard trips above `max:`.
    #
    #     { name: :p95_latency, max: 0.8, value: ->(stage) { Checkout.p95_seconds(since: stage.started_at) } }
    #
    # * Over a rate: `counts:` returns `{ trials:, events: }`, and the guard
    #   trips when at least `min_trials` trials have been counted and
    #   `events / trials` is above `max_rate`. Fewer trials is :thin. Prefer
    #   a SequentialGuard for rates.
    class ThresholdGuard
      include GuardSupport

      attr_reader :name, :max_rate, :min_trials, :max

      def initialize(name:, counts: nil, max_rate: nil, min_trials: 1, value: nil, max: nil)
        @name = name.to_s.to_sym
        raise DefinitionError, "a guard needs a name" if name.to_s.strip.empty?

        value.nil? ? rate!(counts, max_rate, min_trials) : number!(value, max, counts, max_rate)
        freeze
      end

      def check(stage)
        @value ? check_value(stage) : check_rate(stage)
      end

      private

      def rate!(counts, max_rate, min_trials)
        option!(counts.respond_to?(:call), "counts: must respond to call(stage)")
        option!(max_rate.is_a?(Numeric) && max_rate >= 0 && max_rate < 1, "max_rate: must be a number from 0 up to (not including) 1")
        option!(min_trials.is_a?(Integer) && min_trials.positive?, "min_trials: must be a positive Integer")
        @counts = counts
        @max_rate = max_rate
        @min_trials = min_trials
      end

      def number!(value, max, counts, max_rate)
        option!(value.respond_to?(:call), "value: must respond to call(stage)")
        option!(max.is_a?(Numeric), "max: must be a number")
        option!(counts.nil? && max_rate.nil?, "takes value: and max:, or counts: and max_rate:, not both")
        @value = value
        @max = max
      end

      def check_value(stage)
        observed = @value.call(stage)
        return verdict(:thin, nil, "no value yet") if observed.nil?
        raise Error, "guard :#{name} value must be a number, not #{observed.class}" unless observed.is_a?(Numeric)

        verdict(observed > max ? :trip : :pass, nil, "#{format('%g', observed)} (ceiling #{format('%g', max)}; not sequential)")
      end

      def check_rate(stage)
        counts = Plans.counts!(@counts.call(stage), "guard :#{name}")
        trials, events = counts.values_at(:trials, :events)
        return verdict(:thin, counts, "#{trials} of #{min_trials} trials") if trials < min_trials

        rate = events.fdiv(trials)
        status = rate > max_rate ? :trip : :pass
        verdict(status, counts, "#{events}/#{trials} = #{percent(rate)} (ceiling #{percent(max_rate)}; not sequential)")
      end

      def verdict(status, counts, detail)
        Verdict.new(guard: name, status: status, counts: counts, detail: detail, sequential: false)
      end
    end

    # Builds a guard from its Hash in `guards:`:
    #
    # * `counts:` + `max_rate:`              — SequentialGuard (one-sample);
    # * `counts:` + `max_rate:` + `test: :threshold` — ThresholdGuard over a rate;
    # * `counts:` + `max_increase:`          — TwoArmGuard;
    # * `value:` + `max:`                    — ThresholdGuard over a number.
    module GuardBuilder
      module_function

      def build(options)
        options = options.transform_keys(&:to_sym)
        test = options.delete(:test)&.to_sym
        raise DefinitionError, "guard #{options[:name].inspect} test: must be :sequential or :threshold" unless [ nil, :sequential, :threshold ].include?(test)
        if test == :sequential && options.key?(:value)
          raise DefinitionError, "guard #{options[:name].inspect}: value: guards are thresholds; test: :sequential needs counts:"
        end
        return ThresholdGuard.new(**options) if test == :threshold || options.key?(:value)
        return TwoArmGuard.new(**options) if options.key?(:max_increase)

        SequentialGuard.new(**options)
      end
    end
  end
end
