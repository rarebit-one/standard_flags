require "spec_helper"

# A running experiment with variant weights and no percentage splits every
# unit, so a plan reads it as 10,000 bps: StartPlan never ramps it down to
# a first stage (review P6), and ResumePlan's never-ramps-down check sees
# the same.
RSpec.describe StandardFlags::Plans::FlagTarget, "#current_bps", :plans, registry: PlanHelpers::REGISTRY do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    StandardFlags.config.error_reporter = ->(*) { nil }
    travel_to Time.utc(2026, 12, 1, 9)
    op!(plan_ops::SetVariants, :home_hero, weights: { "control" => 5_000, "savings" => 5_000 })
  end

  def target = described_class.new(:home_hero, registry: StandardFlags.registry)
  def units(count) = (1..count).map { |i| "n-#{i}" }

  it "reads a running experiment with no percentage as every unit, and a paused one as none" do
    expect(target.current_bps).to eq(0)
    op!(plan_ops::Start, :home_hero)
    expect(store.rule(:home_hero).percentage_bps).to be_nil
    expect(target.current_bps).to eq(10_000)
  end

  it "reads a running rule with neither a percentage nor weights as no split" do
    store.put_rule(:new_checkout, status: :running)
    expect(described_class.new(:new_checkout, registry: StandardFlags.registry).current_bps).to eq(0)
  end

  it "refuses StartPlan's first stage on a fully enrolled experiment, which keeps enrolling every unit" do
    op!(plan_ops::Start, :home_hero)
    result = op(plan_ops::StartPlan, :quick, target: :home_hero)
    expect([ result.code, result.errors.first ]).to eq([ :invalid, "flag:home_hero already serves 100%; a plan never ramps " \
                                                                   "down, so pass a stage: at or above it" ])
    units(200).each { |key| StandardFlags.variant(:home_hero, for: for_account(key)) }
    expect(store.exposure_rows(:home_hero).size).to eq(200)
    expect(StandardFlags::Plans.store.runs(limit: 10)).to be_empty
  end

  it "lets StartPlan start at the 100% stage, which pins the percentage at 10,000" do
    op!(plan_ops::Start, :home_hero)
    op!(plan_ops::StartPlan, :quick, target: :home_hero, stage: 1)
    expect(store.rule(:home_hero)).to have_attributes(status: "running", percentage_bps: 10_000)
  end

  it "refuses ResumePlan when a person put the experiment back to every unit while the plan was halted" do
    op!(plan_ops::Ramp, :home_hero, bps: 0)
    op!(plan_ops::Start, :home_hero)
    run_id = op!(plan_ops::StartPlan, :quick, target: :home_hero).value[:run][:id]
    op!(plan_ops::HaltPlan, run_id, action: :hold)
    store.put_rule(:home_hero, percentage_bps: nil)
    result = op(plan_ops::ResumePlan, run_id)
    expect(result.code).to eq(:target_drift)
    expect(result.errors.first).to include("a plan never ramps down")
  end
end
