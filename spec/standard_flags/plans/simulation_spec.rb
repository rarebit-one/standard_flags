require "spec_helper"

# Continuous monitoring, simulated: every look adds a batch of trials and
# tests again. Seeded, so the counts are deterministic. The CI runs are
# small; STANDARD_FLAGS_LONG_SIMULATIONS=1 runs 5,000 per case (minutes).
RSpec.describe StandardFlags::Plans::Sequential do
  let(:runs) { long? ? 5_000 : 300 }
  let(:rng) { Random.new(20_261_207) }

  def long?
    ENV["STANDARD_FLAGS_LONG_SIMULATIONS"] == "1"
  end

  # An exact Binomial(trials, rate) draw, by geometric skips between events.
  def binomial(trials, rate)
    return 0 if rate <= 0

    events = 0
    position = 0
    log_miss = Math.log1p(-rate)
    loop do
      position += (Math.log(1 - rng.rand) / log_miss).floor + 1
      break if position > trials

      events += 1
    end
    events
  end

  # [halted?, trials when it halted (or at the end)], looking `looks` times.
  def one_sample_run(rate, ceiling:, batch: 50, looks: 100)
    events = trials = 0
    looks.times do
      events += binomial(batch, rate)
      trials += batch
      log_lr = described_class.one_sample(events: events, trials: trials, p0: ceiling, strength: 100)
      return [ true, trials ] if log_lr >= described_class.boundary(0.05)
    end
    [ false, trials ]
  end

  def threshold_run(rate, ceiling:, batch: 50, looks: 100)
    events = trials = 0
    looks.times do
      events += binomial(batch, rate)
      trials += batch
      return true if trials >= 20 && events.fdiv(trials) > ceiling
    end
    false
  end

  # The TwoArmGuard's own test, with its default floors (30 trials per arm,
  # 10 events across both).
  def two_arm_run(treatment_rate, control_rate, treatment_batch: 100, control_batch: 100, looks: 100, margin: 0)
    guard = StandardFlags::Plans::TwoArmGuard.new(name: :versus, max_increase: margin, counts: ->(arms) { arms })
    treatment = { trials: 0, events: 0 }
    control = { trials: 0, events: 0 }
    looks.times do
      treatment[:events] += binomial(treatment_batch, treatment_rate)
      treatment[:trials] += treatment_batch
      control[:events] += binomial(control_batch, control_rate)
      control[:trials] += control_batch
      return [ true, treatment[:trials] ] if guard.check({ treatment: treatment.dup, control: control.dup }).trip?
    end
    [ false, treatment[:trials] ]
  end

  def split_run(share, expected:, batch: 100, looks: 100)
    hits = misses = 0
    looks.times do
      found = binomial(batch, share)
      hits += found
      misses += batch - found
      return [ true, hits + misses ] if described_class.split(hits: hits, misses: misses, q0: expected, strength: 100) >=
                                        described_class.boundary(0.001)
    end
    [ false, hits + misses ]
  end

  def halt_rate(results)
    results.count(&:first).fdiv(results.size)
  end

  def quantile(results, fraction)
    halted = results.select(&:first).map(&:last).sort
    halted[(halted.size * fraction).floor.clamp(0, halted.size - 1)]
  end

  describe "A/A under continuous monitoring: no harm, so any halt is a false one" do
    it "keeps the one-sample guard's false halts at or below α, at the ceiling itself (its worst case)" do
      expect(halt_rate(Array.new(runs) { one_sample_run(0.05, ceiling: 0.05) })).to be <= 0.05
    end

    # A plan's arms are the rollout and the rest, so they are as unequal as
    # the stage: 1% of traffic against 99% early on, 99% against 1% late.
    {
      "50/50" => [ 500, 500 ], "90/10" => [ 900, 100 ], "99/1" => [ 990, 10 ], "10/90" => [ 100, 900 ], "1/99" => [ 10, 990 ]
    }.each do |split, (treatment_batch, control_batch)|
      [ 0.01, 0.05 ].each do |rate|
        it "keeps the two-arm guard's false halts at or below α with a #{split} split at #{(rate * 100).round}%" do
          results = Array.new(long? ? runs : 200) do
            two_arm_run(rate, rate, treatment_batch: treatment_batch, control_batch: control_batch, looks: long? ? 300 : 100)
          end
          expect(halt_rate(results)).to be <= 0.05
        end
      end
    end

    it "keeps the two-arm guard's false halts at or below α at its margin" do
      results = Array.new(long? ? runs : 200) { two_arm_run(0.06, 0.05, treatment_batch: 900, control_batch: 100, margin: 0.01) }
      expect(halt_rate(results)).to be <= 0.05
    end

    # α is 0.001 here, too small to measure in 300 runs: the short run only
    # rules out a rate far above it (4 or more halts would be under 0.5%
    # likely at α); the long run measures it.
    it "keeps the split test's false halts at or below its α" do
      halts = Array.new(runs) { split_run(0.1, expected: 0.1) }.count(&:first)
      expect(long? ? halts.fdiv(runs) : halts).to be <= (long? ? 0.002 : 3)
    end

    it "shows why a threshold isn't enough: looked at every tick, it halts most A/A runs" do
      expect(Array.new(runs) { threshold_run(0.05, ceiling: 0.05) }.count(&:itself).fdiv(runs)).to be > 0.5
    end
  end

  describe "an injected regression, under continuous monitoring, halts within the expected sample" do
    it "catches a doubled rate (10% against a 5% ceiling) within 1,000 trials in 95% of runs" do
      results = Array.new(runs) { one_sample_run(0.10, ceiling: 0.05) }
      expect([ halt_rate(results), quantile(results, 0.95) ]).to satisfy { |rate, p95| rate >= 0.99 && p95 <= 1_000 }
    end

    it "catches 8% against a 5% control within 3,000 trials per arm in 95% of runs" do
      results = Array.new(runs) { two_arm_run(0.08, 0.05) }
      expect([ halt_rate(results), quantile(results, 0.95) ]).to satisfy { |rate, p95| rate >= 0.95 && p95 <= 3_000 }
    end

    it "catches a split of 8% where 10% was expected within 10,000 units in 95% of runs" do
      results = Array.new(runs) { split_run(0.08, expected: 0.1) }
      expect([ halt_rate(results), quantile(results, 0.95) ]).to satisfy { |rate, p95| rate >= 0.95 && p95 <= 10_000 }
    end
  end
end
