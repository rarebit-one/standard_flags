require "spec_helper"
require "json"

RSpec.describe StandardFlags::Plans::Sequential do
  fixtures = JSON.parse(File.read(File.expand_path("../../fixtures/plans/sequential_decisions.json", __dir__)))

  def log_e_value(item)
    case item["test"]
    when "one_sample"
      described_class.one_sample(events: item["events"], trials: item["trials"], p0: item["p0"], strength: item["strength"])
    when "two_arm"
      arm = ->(hash) { hash.transform_keys(&:to_sym) }
      described_class.two_arm(treatment: arm.call(item["treatment"]), control: arm.call(item["control"]), margin: item["margin"],
                              scale: item["scale"])
    when "split"
      described_class.split(hits: item["hits"], misses: item["misses"], q0: item["q0"], strength: item["strength"])
    end
  end

  def decision(item, value)
    return "pass" if value < described_class.boundary(item["alpha"])

    item["test"] == "split" ? "srm" : "trip"
  end

  # The fixtures are generated from this implementation and pinned: they
  # catch a change in behaviour, not an error in the mathematics. The
  # numerical-integration examples below check the mathematics.
  describe "the pinned decisions (spec/fixtures/plans/sequential_decisions.json)" do
    fixtures["cases"].each_with_index do |item, index|
      it "case #{index + 1}: #{item['test']} → #{item['decision']}" do
        value = log_e_value(item)
        expect([ value.round(6), decision(item, value) ]).to eq([ item["log_e_value"], item["decision"] ])
      end
    end
  end

  # The closed forms against the mixtures they stand for, integrated
  # numerically (midpoint rule), so the fixtures can't pin a wrong formula.
  describe "against numerical integration" do
    def integrate(from, to, steps = 20_000)
      width = (to - from) / steps
      (0...steps).sum { |i| yield(from + ((i + 0.5) * width)) } * width
    end

    it "computes the one-sample mixture exactly" do
      p0 = 0.05
      a = p0 * 100
      b = (1 - p0) * 100
      [ [ 2, 10 ], [ 12, 100 ], [ 30, 300 ] ].each do |events, trials|
        weight = ->(p) { Math.exp(((a - 1) * Math.log(p)) + ((b - 1) * Math.log(1 - p))) }
        ratio = ->(p) { Math.exp((events * Math.log(p / p0)) + ((trials - events) * Math.log((1 - p) / (1 - p0)))) }
        expected = Math.log(integrate(p0, 1.0) { |p| weight.call(p) * ratio.call(p) } / integrate(p0, 1.0) { |p| weight.call(p) })
        expect(described_class.one_sample(events: events, trials: trials, p0: p0, strength: 100)).to be_within(1e-5).of(expected)
      end
    end

    it "computes the two-arm half-normal mixture exactly" do
      treatment = { trials: 1000, events: 80 }
      control = { trials: 1000, events: 50 }
      scale = 0.02
      difference = 0.03
      variance = [ described_class.constrained_variance(treatment, control, 0),
                   described_class.smoothed_variance(treatment) + described_class.smoothed_variance(control) ].max
      density = ->(u) { 2 / (scale * Math.sqrt(2 * Math::PI)) * Math.exp(-(u**2) / (2 * (scale**2))) }
      ratio = ->(u) { Math.exp((u * difference / variance) - ((u**2) / (2 * variance))) }
      expected = Math.log(integrate(0.0, 0.3) { |u| density.call(u) * ratio.call(u) })
      expect(described_class.two_arm(treatment: treatment, control: control, margin: 0, scale: scale)).to be_within(1e-5).of(expected)
    end

    it "computes the split mixture exactly" do
      q0 = 0.1
      a = q0 * 100
      b = (1 - q0) * 100
      weight = ->(q) { Math.exp(((a - 1) * Math.log(q)) + ((b - 1) * Math.log(1 - q)) - described_class.log_beta(a, b)) }
      ratio = ->(q) { Math.exp((60 * Math.log(q / q0)) + (940 * Math.log((1 - q) / (1 - q0)))) }
      expected = Math.log(integrate(1e-9, 1 - 1e-9, 200_000) { |q| weight.call(q) * ratio.call(q) })
      expect(described_class.split(hits: 60, misses: 940, q0: q0, strength: 100)).to be_within(1e-4).of(expected)
    end
  end

  describe "the constrained rates (Farrington–Manning)" do
    let(:treatment) { { trials: 900, events: 63 } }
    let(:control) { { trials: 100, events: 5 } }

    it "pools the rates at margin 0" do
      expect(described_class.constrained_rates(treatment, control, 0)).to eq([ 0.068, 0.068 ])
    end

    it "maximises the likelihood under the margin" do
      p_t, p_c = described_class.constrained_rates(treatment, control, 0.01)
      log_likelihood = lambda do |rate_t|
        rate_c = rate_t - 0.01
        (63 * Math.log(rate_t)) + (837 * Math.log(1 - rate_t)) + (5 * Math.log(rate_c)) + (95 * Math.log(1 - rate_c))
      end
      expect(p_t - p_c).to be_within(1e-12).of(0.01)
      expect([ log_likelihood.call(p_t - 1e-4), log_likelihood.call(p_t + 1e-4) ]).to all(be < log_likelihood.call(p_t))
    end
  end

  describe "numerics" do
    it "never reads zero events as evidence of harm, however small the ceiling" do
      expect(described_class.one_sample(events: 0, trials: 1_000_000_000, p0: 1e-8, strength: 100)).to be <= 0
    end

    it "stays finite for large counts and tiny ceilings" do
      values = [ described_class.one_sample(events: 50_000, trials: 1_000_000, p0: 0.05, strength: 100),
                 described_class.one_sample(events: 0, trials: 1_000_000, p0: 0.0001, strength: 100),
                 described_class.two_arm(treatment: { trials: 10**6, events: 0 }, control: { trials: 10**6, events: 10**5 },
                                         margin: 0, scale: 0.02),
                 described_class.split(hits: 0, misses: 10**6, q0: 0.5, strength: 100) ]
      expect(values).to all(be_finite)
    end

    it "has the incomplete beta tail at its edges" do
      expect([ described_class.log_upper_beta(0, 2, 3), described_class.log_upper_beta(1, 2, 3) ]).to eq([ 0.0, -Float::INFINITY ])
      expect(Math.exp(described_class.log_upper_beta(0.5, 1, 1))).to be_within(1e-12).of(0.5)
      expect(Math.exp(described_class.log_upper_beta(0.9, 2, 2))).to be_within(1e-12).of(1 - ((3 * (0.9**2)) - (2 * (0.9**3))))
    end

    # The asymptotic series of the normal tail to one more term than the
    # code uses, so the reference is the more accurate of the two.
    it "uses the Mills ratio, to second order, far in the normal tail" do
      [ -30.0001, -40.0 ].each do |z|
        series = Math.log1p((-1 / (z**2)) + (3 / (z**4)) - (15 / (z**6)))
        reference = (-(z**2) / 2) - Math.log(-z) - (0.5 * Math.log(2 * Math::PI)) + series
        expect(described_class.log_normal_cdf(z)).to be_within(1e-7).of(reference)
      end
      expect(described_class.log_normal_cdf(-29.9999) - described_class.log_normal_cdf(-30.0001)).to be_within(1e-2).of(0.006)
    end
  end
end
