module StandardFlags
  # Sample ratio mismatch: whether an experiment's exposures are split the
  # way its weights say they should be. A χ² goodness-of-fit test of the
  # exposure counts per variant against the weights, alarming at p <
  # 0.001, and only once the sample is large enough to test.
  #
  # A mismatch means the counts can't be trusted (a bug in who gets
  # exposed, bots, a broken variant), not that a variant is better or worse.
  module SRM
    # Alarm below this p-value.
    ALARM = 0.001
    # The smallest expected count per weighted variant for the χ²
    # approximation to hold; below it the sample is thin.
    MIN_EXPECTED = 5

    # * status   — :ok, :mismatch, or :thin (too few exposures to test).
    #              A split with one weighted variant has nothing to test:
    #              :ok, unless another variant was exposed. Readouts (see
    #              Exposures.srm) also report periods they won't test:
    #              :unknown_weights (what served them isn't known) and
    #              :untestable (a sticky: false flag whose weights changed).
    # * total    — exposures counted.
    # * chi2, df, p — the test; nil when it didn't run (thin, a single
    #              weighted variant, or a variant weighted 0 exposed, which
    #              is a mismatch outright).
    # * expected — `{ value => Float }` per weighted variant.
    Result = Data.define(:status, :total, :chi2, :df, :p, :expected)

    module_function

    # `counts` and `weights` are `{ value => Integer }` (weights in basis
    # points, summing to 10,000). `minimum` is the fewest exposures worth
    # testing.
    def test(counts, weights, minimum:)
      weighted = weights.select { |_, weight| weight.positive? }
      total = counts.values.sum
      expected = weighted.to_h { |value, weight| [ value, total * weight / Bucket::BUCKETS.to_f ] }
      df = weighted.size - 1
      if counts.any? { |value, count| count.positive? && !weighted.key?(value) }
        return Result.new(status: :mismatch, total: total, chi2: nil, df: df, p: nil, expected: expected)
      end
      return Result.new(status: :ok, total: total, chi2: nil, df: df, p: nil, expected: expected) if df < 1
      if total < minimum || expected.values.any? { |count| count < MIN_EXPECTED }
        return Result.new(status: :thin, total: total, chi2: nil, df: df, p: nil, expected: expected)
      end

      chi2 = expected.sum { |value, count| ((counts.fetch(value, 0) - count)**2) / count }
      p = Gamma.upper(df / 2.0, chi2 / 2.0)
      Result.new(status: p < ALARM ? :mismatch : :ok, total: total, chi2: chi2, df: df, p: p, expected: expected)
    end

    # A Result for counts that weren't tested, with `status` saying why.
    def untested(counts, status)
      Result.new(status: status, total: counts.values.sum, chi2: nil, df: nil, p: nil, expected: {})
    end

    # The regularised upper incomplete gamma function Q(a, x), which gives
    # the χ² survival function as Q(df / 2, χ² / 2): a series below a + 1,
    # a continued fraction above (Numerical Recipes, gammq).
    module Gamma
      EPSILON = 1e-14
      TINY = 1e-300
      LIMIT = 1_000

      module_function

      def upper(a, x)
        return 1.0 if x <= 0

        x < a + 1 ? 1.0 - series(a, x) : fraction(a, x)
      end

      def series(a, x)
        term = sum = 1.0 / a
        n = a
        LIMIT.times do
          n += 1
          term *= x / n
          sum += term
          break if term.abs < sum.abs * EPSILON
        end
        sum * Math.exp(-x + (a * Math.log(x)) - Math.lgamma(a).first)
      end

      def fraction(a, x)
        b = x + 1 - a
        c = 1.0 / TINY
        d = 1.0 / b
        h = d
        (1..LIMIT).each do |i|
          an = -i * (i - a)
          b += 2
          d = an * d + b
          d = TINY if d.abs < TINY
          c = b + (an / c)
          c = TINY if c.abs < TINY
          d = 1.0 / d
          delta = d * c
          h *= delta
          break if (delta - 1).abs < EPSILON
        end
        Math.exp(-x + (a * Math.log(x)) - Math.lgamma(a).first) * h
      end
    end
  end
end
