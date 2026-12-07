require "spec_helper"

# The per-stage split check, on a flag that logs exposures, with exposures
# written by real evaluations (the ledger's own claim path).
RSpec.describe StandardFlags::Plans::SplitCheck, :plans, registry: PlanHelpers::SPLIT_REGISTRY do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    StandardFlags.config.error_reporter = ->(*) { nil }
    travel_to Time.utc(2026, 12, 1, 9)
  end

  def start(plan = :wide, key = :logged_checkout)
    op!(plan_ops::StartPlan, plan, target: key).value[:run][:id]
  end

  # Advances a stage, then waits out its settle window.
  def advance(id)
    travel 60
    op!(plan_ops::AdvancePlan, id)
    settle
  end

  def settle = travel(described_class.settle)

  def run(id) = StandardFlags::Plans.store.run(id)

  def check(id)
    target = StandardFlags::Plans::FlagTarget.new(:logged_checkout, registry: StandardFlags.registry)
    described_class.new(run(id)).check(StandardFlags::Plans::Stage.new(run_id: id, plan: nil, target: target, index: 0, bps: 0,
                                                                       started_at: run(id).stage_started_at))
  end

  def rollout?(unit_key, bps)
    StandardFlags::Bucket.v2("rollout", store.rule(:logged_checkout).salt, unit_key) < bps
  end

  def visit(keys)
    keys.each { |key| StandardFlags.on?(:logged_checkout, for: for_account(key)) }
    StandardFlags::Memo.clear!
  end

  def units(prefix, count) = (1..count).map { |i| "#{prefix}-#{i}" }

  it "says why it doesn't apply, and is off with srm: false" do
    reason = lambda do |plan, key|
      described_class.skip_reason(StandardFlags.registry.plan(plan), run(start(plan, key)), StandardFlags.registry)
    end
    expect([ reason.call(:wide, :logged_checkout), reason.call(:wide, :quiet_checkout) ])
      .to eq([ nil, "not applicable: :quiet_checkout doesn't log exposures" ])
    op!(plan_ops::CancelPlan, "1")
    expect(reason.call(:unchecked, :logged_checkout)).to eq("off (srm: false)")
  end

  it "counts the units first seen in the stage, by the value they were served, from the first stage on" do
    id = start
    settle
    fresh = units("new", 600)
    visit(fresh)
    hits = fresh.count { |key| rollout?(key, 1_000) }
    expect(check(id)).to have_attributes(status: :pass, counts: { hits: hits, misses: 600 - hits }, sequential: true)
  end

  # A process that read the rules before the stage began serves the previous
  # percentage until its next refresh (and a unit of work keeps its rules to
  # the end), so a stage's first units can be served the old split.
  it "leaves out units first seen while the stage settles" do
    id = start
    travel 60
    op!(plan_ops::AdvancePlan, id)
    salt = store.rule(:logged_checkout).salt
    stale = units("stale", 2_000).reject { |key| StandardFlags::Bucket.v2("rollout", salt, key) < 1_000 }
    stale.each { |key| store.put_exposure(:logged_checkout, unit: :account, unit_key: key, value: false) }
    travel described_class.settle - 1
    expect(check(id).counts).to eq(hits: 0, misses: 0)
    travel 1
    fresh = units("new", 600)
    visit(fresh)
    hits = fresh.count { |key| rollout?(key, 5_000) }
    expect(check(id)).to have_attributes(status: :pass, counts: { hits: hits, misses: 600 - hits })
  end

  # Review repro: units seen at 1% that skip the 10% stage and return at 50%
  # get their rows rewritten; counting rewritten rows held clean plans.
  it "leaves out units seen in an earlier stage, whenever they return" do
    id = start(:ramp)
    visit(units("early", 4_000))
    advance(id)
    advance(id)
    visit(units("early", 4_000))
    late = units("late", 4_000)
    visit(late)
    hits = late.count { |key| rollout?(key, 5_000) }
    expect(check(id)).to have_attributes(status: :pass, counts: { hits: hits, misses: 4_000 - hits })
  end

  # Review repro: a flag ramped to 30% and back before the plan leaves stale
  # "on" rows that flip when those units return.
  it "leaves out units the flag served before the plan" do
    op!(plan_ops::Ramp, :logged_checkout, bps: 3_000)
    op!(plan_ops::Start, :logged_checkout)
    visit(units("old", 4_000))
    op!(plan_ops::Ramp, :logged_checkout, bps: 0)
    id = start(:ramp)
    advance(id)
    visit(units("old", 4_000))
    fresh = units("new", 4_000)
    visit(fresh)
    hits = fresh.count { |key| rollout?(key, 1_000) }
    expect(check(id)).to have_attributes(status: :pass, counts: { hits: hits, misses: 4_000 - hits })
  end

  it "holds the plan when the rollout's units go missing from the ledger" do
    id = start
    advance(id)
    salt = store.rule(:logged_checkout).salt
    units("lost", 2_000).reject { |key| StandardFlags::Bucket.v2("rollout", salt, key) < 5_000 }.each do |key|
      store.put_exposure(:logged_checkout, unit: :account, unit_key: key, value: false)
    end
    expect(actions(tick!)).to eq([ :halted ])
    expect(run(id)).to have_attributes(halt_cause: "srm", halt_action: "hold")
    expect(run(id).halt_reason).to start_with("guard :split found a sample ratio mismatch: 0 of ")
  end

  it "passes, saying why, without first exposures or at 100%" do
    id = start
    allow(store).to receive(:first_seen_counts).and_return(nil)
    expect(check(id).detail).to eq("the exposure ledger doesn't record first exposures (run the migrations generator)")
    2.times { op!(plan_ops::AdvancePlan, id) }
    expect(check(id).detail).to eq("nothing to compare at 100%")
  end

  describe "a plan without one" do
    let(:audit_rows) { [] }

    before { install_audit_rows }
    after { StandardFlags::Operations::Audit.reset! }

    it "says why in the tick's evidence" do
      start(:wide, :quiet_checkout)
      travel 3_601
      tick!
      _, advanced = audit_rows.find { |event, _| event == "standard_flags.plan.advanced" }
      expect(advanced[:evidence]).to include(split_check: "not applicable: :quiet_checkout doesn't log exposures")
    end
  end
end
