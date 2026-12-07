module StandardFlags
  module Plans
    # The statistics behind the sequential guards: mixture likelihood ratios
    # ("e-values") that stay valid however often they are looked at.
    #
    # Each statistic Λ is a nonnegative supermartingale under the null
    # hypothesis, so by Ville's inequality the chance it ever reaches 1/α is
    # at most α, at every tick, forever. A guard trips once log Λ ≥ log(1/α).
    # All work is in logs, so large counts never overflow.
    #
    # * one_sample — events among trials against a ceiling p0. Null: the
    #   rate is at most p0. Λ mixes the likelihood ratio of every rate p > p0
    #   against p0 over a Beta(p0·k, (1 − p0)·k) prior truncated to (p0, 1)
    #   (k = prior strength). It has a closed form through the regularised
    #   incomplete beta function, so it is exact for any count, small ones
    #   included.
    # * two_arm — the absolute difference of two rates, treatment minus
    #   control, against a margin δ. Null: the difference is at most δ. Λ
    #   mixes the normal likelihood ratio of the estimated difference over a
    #   half-normal prior of scale τ on differences above δ (the mixture
    #   SPRT; asymptotic). The difference's variance is the larger of the
    #   null-constrained one (Farrington–Manning: the rates' maximum
    #   likelihood under p_T − p_C = δ, which is the pooled rate at δ = 0)
    #   and the unconstrained one. Either alone under-covers when one arm is
    #   much smaller than the other (the constrained one when treatment is
    #   small, the unconstrained one when control is), as a plan's early and
    #   late stages make them.
    # * split — a two-sided test that a share is q0, for sample ratio
    #   mismatch: a Beta(q0·k, (1 − q0)·k) mixture of binomial likelihood
    #   ratios (a martingale under the null).
    #
    # @api private
    module Sequential
      EPSILON = 1e-14
      TINY = 1e-300
      MAX_ITERATIONS = 100_000
      LOG_SQRT_2PI = 0.5 * Math.log(2 * Math::PI)

      module_function

      # log Λ for `events` of `trials` against ceiling `p0`.
      def one_sample(events:, trials:, p0:, strength:)
        failures = trials - events
        a = p0 * strength
        b = (1 - p0) * strength
        posterior = log_beta(a + events, b + failures) + log_upper_beta(p0, a + events, b + failures)
        prior = log_beta(a, b) + log_upper_beta(p0, a, b)
        value = posterior - prior - (events * Math.log(p0)) - (failures * Math.log1p(-p0))
        # With no events every rate above the ceiling fits worse than the
        # ceiling itself, so Λ < 1; only rounding could say otherwise.
        events.zero? ? [ value, 0.0 ].min : value
      end

      # log Λ for treatment minus control above `margin`, with prior scale
      # `scale` (in absolute rate units). Rates in the variance are kept at
      # least half an event from 0 and 1, so an arm with no events still has
      # a variance.
      def two_arm(treatment:, control:, margin:, scale:)
        difference = rate(treatment) - rate(control)
        variance = [ constrained_variance(treatment, control, margin), smoothed_variance(treatment) + smoothed_variance(control) ].max
        precision = (1 / variance) + (1 / (scale**2))
        drift = (difference - margin) / variance
        Math.log(2) - (0.5 * Math.log((variance + (scale**2)) / variance)) + ((drift**2) / (2 * precision)) +
          log_normal_cdf(drift / Math.sqrt(precision))
      end

      # log Λ for `hits` of `hits + misses` against share `q0` (two-sided).
      def split(hits:, misses:, q0:, strength:)
        a = q0 * strength
        b = (1 - q0) * strength
        log_beta(a + hits, b + misses) - log_beta(a, b) - (hits * Math.log(q0)) - (misses * Math.log1p(-q0))
      end

      def boundary(alpha)
        Math.log(1 / alpha)
      end

      def log_beta(a, b)
        Math.lgamma(a).first + Math.lgamma(b).first - Math.lgamma(a + b).first
      end

      # log(1 − I_x(a, b)), the log upper tail of a Beta(a, b) beyond x.
      def log_upper_beta(x, a, b)
        return 0.0 if x <= 0
        return -Float::INFINITY if x >= 1

        front = (a * Math.log(x)) + (b * Math.log1p(-x)) - log_beta(a, b)
        if x < (a + 1) / (a + b + 2)
          Math.log1p(-Math.exp(front + Math.log(continued_fraction(a, b, x)) - Math.log(a)))
        else
          front + Math.log(continued_fraction(b, a, 1 - x)) - Math.log(b)
        end
      end

      # The continued fraction for the incomplete beta function (modified
      # Lentz's method).
      def continued_fraction(a, b, x)
        c = 1.0
        d = nonzero(1 - ((a + b) * x / (a + 1)))
        d = 1 / d
        h = d
        (1..MAX_ITERATIONS).each do |m|
          even = m * (b - m) * x / ((a - 1 + (2 * m)) * (a + (2 * m)))
          d = 1 / nonzero(1 + (even * d))
          c = nonzero(1 + (even / c))
          h *= d * c
          odd = -(a + m) * (a + b + m) * x / ((a + (2 * m)) * (a + 1 + (2 * m)))
          d = 1 / nonzero(1 + (odd * d))
          c = nonzero(1 + (odd / c))
          step = d * c
          h *= step
          return h if (step - 1).abs < EPSILON
        end
        h
      end

      def nonzero(value)
        value.abs < TINY ? TINY : value
      end

      def log_normal_cdf(z)
        return Math.log(0.5 * Math.erfc(-z / Math.sqrt(2))) if z > -30

        # Mills' ratio to second order, where erfc underflows.
        (-(z**2) / 2) - Math.log(-z) - LOG_SQRT_2PI + Math.log1p((-1 / (z**2)) + (3 / (z**4)))
      end

      def rate(arm)
        arm[:events].fdiv(arm[:trials])
      end

      # The variance of the difference at the rates that maximise the
      # likelihood under p_T − p_C = margin (Farrington and Manning, 1990):
      # the root of a cubic, in closed form. At margin 0 it is the pooled
      # rate's.
      def constrained_variance(treatment, control, margin)
        p_t, p_c = constrained_rates(treatment, control, margin)
        floor = 0.5 / (treatment[:trials] + control[:trials])
        p_t = p_t.clamp(floor, 1 - floor)
        p_c = p_c.clamp(floor, 1 - floor)
        (p_t * (1 - p_t) / treatment[:trials]) + (p_c * (1 - p_c) / control[:trials])
      end

      def constrained_rates(treatment, control, margin)
        n_t = treatment[:trials].to_f
        n_c = control[:trials].to_f
        if margin.zero?
          pooled = (treatment[:events] + control[:events]) / (n_t + n_c)
          return [ pooled, pooled ]
        end

        r_t = treatment[:events] / n_t
        r_c = control[:events] / n_c
        theta = n_c / n_t
        a = 1 + theta
        b = -(1 + theta + r_t + (theta * r_c) + (margin * (theta + 2)))
        c = (margin**2) + (margin * ((2 * r_t) + theta + 1)) + r_t + (theta * r_c)
        d = -r_t * margin * (1 + margin)
        v = ((b**3) / (27 * (a**3))) - (b * c / (6 * (a**2))) + (d / (2 * a))
        u = (v.negative? ? -1 : 1) * Math.sqrt([ ((b**2) / (9 * (a**2))) - (c / (3 * a)), 0.0 ].max)
        w = u.zero? ? 0.0 : (Math::PI + Math.acos((v / (u**3)).clamp(-1.0, 1.0))) / 3
        p_t = (2 * u * Math.cos(w)) - (b / (3 * a))
        [ p_t, p_t - margin ]
      end

      def smoothed_variance(arm)
        p = (arm[:events] + 0.5) / (arm[:trials] + 1.0)
        p * (1 - p) / arm[:trials]
      end
    end
  end
end
