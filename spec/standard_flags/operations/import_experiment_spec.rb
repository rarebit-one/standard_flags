require "spec_helper"

RSpec.describe StandardFlags::Operations::ImportExperiment, registry: OperationHelpers::REGISTRY do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }
  let(:ops) { StandardFlags::Operations }
  let(:started) { Time.utc(2026, 10, 1, 9) }
  let(:changed) { Time.utc(2026, 10, 20, 9) }
  let(:args) do
    { salt: "hero-import", status: "running", weights: { control: 34, savings: 33, privacy: 33 }, since: changed,
      history: [ { since: started, weights: { control: 50, savings: 50, privacy: 0 } } ] }
  end

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
  end

  def import(**overrides)
    op(described_class, :imported_hero, **args, **overrides)
  end

  it "creates a hash version 1 rule with the old salt, weights × 100, epoch 1 and the weight history it served" do
    events = events_during { expect(import).to be_success }
    rule = store.rule(:imported_hero)
    expect(rule.to_h.slice(:status, :hash_version, :salt, :percentage_bps, :exposure_epoch, :stop_value))
      .to eq(status: "running", hash_version: 1, salt: "hero-import", percentage_bps: nil, exposure_epoch: 1, stop_value: nil)
    expect(rule.weights).to eq("control" => 3_400, "savings" => 3_300, "privacy" => 3_300)
    expect(rule.weight_history).to eq([
      { "epoch" => 1, "since" => "2026-10-01T09:00:00.000000Z", "weights" => { "control" => 5_000, "savings" => 5_000, "privacy" => 0 } },
      { "epoch" => 1, "since" => "2026-10-20T09:00:00.000000Z", "weights" => { "control" => 3_400, "savings" => 3_300, "privacy" => 3_300 } }
    ])
    name, payload = events.first
    expect([ name, payload.slice(:epoch, :reason, :history), payload[:after].slice(:status, :hash_version, :salt, :exposure_epoch) ])
      .to eq([ "standard_flags.flag.imported", { epoch: 1, reason: "spec", history: rule.weight_history },
               { status: "running", hash_version: 1, salt: "hero-import", exposure_epoch: 1 } ])
  end

  it "serves every unit what version 1 assigns under the current weights, as the old system did" do
    import
    (1..200).each do |id|
      expected = StandardFlags::Bucket.layout(StandardFlags::Bucket.v1("hero-import", id.to_s),
                                              { "control" => 3_400, "savings" => 3_300, "privacy" => 3_300 }, %w[control savings privacy])
      expect(StandardFlags.variant(:imported_hero, for: for_account(id))).to eq(expected)
    end
  end

  it "takes ISO 8601 times, a stopped status with its stop value, and no history" do
    expect(import(status: "stopped", stop_value: "savings", since: "2026-10-20T09:00:00Z", history: nil)).to be_success
    rule = store.rule(:imported_hero)
    expect([ rule.status, rule.stop_value, rule.weight_history.size ]).to eq([ "stopped", "savings", 1 ])
    expect(StandardFlags::Exposures.srm(:imported_hero)[:periods].map { |period| period[:since] }).to eq([ changed ])
  end

  it "lets sample ratio checks test each imported period against its own weights" do
    import
    srm = StandardFlags::Exposures.srm(:imported_hero)
    expect(srm[:periods].map { |period| [ period[:since], period[:known], period[:weights]["privacy"] ] })
      .to eq([ [ started, true, 0 ], [ changed, true, 3_300 ] ])
  end

  describe "refusals, writing nothing" do
    def refused(**overrides)
      result = import(**overrides)
      expect(result).to have_attributes(success?: false, code: :invalid)
      expect(store.rule(:imported_hero)).to be_nil
      result.errors.first
    end

    it "refuses weights that aren't whole percentages summing to 100, or name undeclared variants" do
      expect(refused(weights: { control: 3_400, savings: 3_300, privacy: 3_300 })).to include("whole percentages summing to 100")
      expect(refused(weights: { control: 50.5, savings: 49.5 })).to include("whole percentages")
      expect(refused(weights: { control: 50, nope: 50 })).to include("variant")
    end

    it "refuses a status it doesn't know, or a stopped rule with no stop value" do
      expect(refused(status: "archived")).to include("draft/running/paused/stopped")
      expect(refused(status: "stopped")).to include("stop_value")
      expect(refused(status: "stopped", stop_value: "nope")).to include("stop_value")
    end

    it "refuses periods out of order, in the future, unparseable, or naming other variants" do
      expect(refused(history: [ { since: changed + 1, weights: { control: 50, savings: 50, privacy: 0 } } ])).to include("start after")
      expect(refused(since: Time.now.utc + 3_600, history: nil)).to include("in the future")
      expect(refused(since: "yesterday")).to include("ISO 8601")
      expect(refused(since: 42)).to include("a Time or an ISO 8601 string")
      expect(refused(history: [ { since: started, weights: { control: 50, savings: 50 } } ])).to include("same variants")
    end

    it "refuses a history that isn't a list of periods" do
      expect(refused(history: "x")).to include("list of { since:, weights: }")
      expect(refused(history: [ 3 ])).to include("list of { since:, weights: }")
    end

    it "refuses a salt the flag doesn't declare, a flag without version 1 bucketing, and a non-experiment" do
      expect(refused(salt: "other")).to include('bucketing: { version: 1, salt: "other" }')
      expect(refused(salt: " ")).to include("non-blank String")
      expect(op(described_class, :home_hero, **args).errors.first).to include("must declare bucketing")
      expect(op(described_class, :legacy_ramp, **args, salt: "legacy-salt").errors.first).to include("not an experiment")
    end

    it "refuses a flag that already has a stored rule" do
      expect(import).to be_success
      result = import
      expect(result.errors.first).to include("already has a stored rule")
      store.put_rule(:imported_hero, status: :draft)
      expect(import.errors.first).to include("already has a stored rule")
    end

    it "refuses a store without the exposure ledger or the weight history" do
      allow(store).to receive(:experiment_columns?).and_return(false)
      expect(refused).to include("run bin/rails g standard_flags:migrations")
    end
  end
end
