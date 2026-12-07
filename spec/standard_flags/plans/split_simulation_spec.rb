require "spec_helper"

# The split check end to end through the ledger, over a whole ramp, with
# units that keep coming back: every look claims a batch of new units and a
# batch of returning ones (the ledger's own claim path, which rewrites a
# row when a unit's value changes), then checks the stage.
RSpec.describe StandardFlags::Plans::SplitCheck, :plans, registry: PlanHelpers::SPLIT_REGISTRY do
  let(:rng) { Random.new(20_261_207) }
  let(:ramp) { [ 100, 1_000, 5_000, 10_000 ] }

  def long?
    ENV["STANDARD_FLAGS_LONG_SIMULATIONS"] == "1"
  end

  # Whether any look of a 1% → 10% → 50% → 100% ramp held the plan (there
  # is nothing to compare at 100%, so the last stage only claims). Each
  # stage's first look, inside its settle window, is served the previous
  # percentage. `logged` is the chance a unit served the rollout value is
  # recorded (1 is A/A).
  def ramp_run(index, logged: 1.0, looks: 15, new_units: 40, returning: 80)
    store = StandardFlags::Runtime::MemoryStore.new
    StandardFlags.config.runtime_store = store
    store.put_rule(:logged_checkout, status: :running, percentage_bps: ramp.first, salt: "run-#{index}")
    rule = store.rule(:logged_checkout)
    seen = []
    target = StandardFlags::Plans::FlagTarget.new(:logged_checkout, registry: StandardFlags.registry)
    ramp.each_with_index.any? do |bps, stage|
      store.put_rule(:logged_checkout, percentage_bps: bps)
      started = Time.now.utc
      run = StandardFlags::Plans::Run.build(id: "1", plan: "ramp", target_type: "flag", target_key: "logged_checkout",
                                            status: "running", stages: ramp, stage_index: stage, stage_bps: bps,
                                            stage_started_at: started)
      looks.times.any? do |look|
        travel 60
        # Processes still on the previous percentage until they refresh.
        served = look.zero? && stage.positive? ? ramp[stage - 1] : bps
        fresh = Array.new(new_units) { "u#{index}-#{seen.size}-#{rng.rand(1 << 30)}" }
        back = Array.new([ returning, seen.size ].min) { seen[rng.rand(seen.size)] }
        entries = (fresh + back).uniq.filter_map do |key|
          on = StandardFlags::Bucket.v2("rollout", rule.salt, key) < served
          next if on && rng.rand >= logged

          [ key, on ? "on" : "off" ]
        end
        seen.concat(fresh)
        store.claim_exposures(rule_id: rule.id, epoch: 1, unit: "account", entries: entries, replace: true)
        stage_of = StandardFlags::Plans::Stage.new(run_id: "1", plan: nil, target: target, index: stage, bps: bps, started_at: started)
        described_class.new(run).check(stage_of).srm?
      end
    end
  end

  before { StandardFlags.config.runtime_rules = true }

  it "never holds a clean ramp with returning units (A/A)" do
    halts = Array.new(long? ? 2_000 : 60) { |index| ramp_run(index) }.count(&:itself)
    expect(halts).to be <= (long? ? 4 : 1)
  end

  it "holds a ramp that loses a fifth of the rollout's units from the ledger" do
    halts = Array.new(long? ? 500 : 20) { |index| ramp_run(index, logged: 0.8, looks: 30, new_units: 200) }.count(&:itself)
    expect(halts.fdiv(long? ? 500 : 20)).to be >= 0.9
  end
end
