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

  # A rule created by an operation gets a random salt, so an example that
  # hashes units and then asserts the check passes would fail now and then
  # (about 2 in 100,000 runs each, at the 0.001 alarm). Those examples seed
  # the rule with a fixed salt, chosen so each of their checks passes
  # comfortably (every e-value below 0.6, every count within 1.3 standard
  # deviations of its share).
  def fixed_salt!
    store.put_rule(:logged_checkout, salt: "logged-checkout-split")
  end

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
    fixed_salt!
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
    fixed_salt!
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
    fixed_salt!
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
    fixed_salt!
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

  describe "config.count_filter (review P4)" do
    let(:audit_rows) { [] }

    before { install_audit_rows }

    after do
      StandardFlags.config.count_filter = nil
      StandardFlags::Operations::Audit.reset!
    end

    # 60 units first seen at 10%, all in the rollout: 0 misses, a cell a
    # small-cell filter suppresses.
    def all_hits(id)
      settle
      visit(units("u", 3_000).select { |key| rollout?(key, 1_000) }.first(60))
      id
    end

    it "decides on the raw counts but shows none, nor a percentage, when a cell is suppressed" do
      StandardFlags.config.count_filter = ->(counts, key:) { counts.transform_values { |n| n < 3 ? nil : n } } # rubocop:disable Lint/UnusedBlockArgument
      id = all_hits(start)
      expect(check(id)).to have_attributes(status: :srm, counts: nil)
      tick!
      halted = run(id)
      expect(halted).to have_attributes(status: "halted", halt_cause: "srm", halt_reason: match(/\Aguard :split found a sample ratio mismatch: units first seen in this stage, served on or not \(counts hidden by config.count_filter\): e-value \S+ \(halts at 1000\)\z/))
      _, row = audit_rows.find { |event, _| event == "standard_flags.plan.halted" }
      split = row[:evidence][:verdicts].find { |verdict| verdict[:guard] == :split }
      expect(split).not_to have_key(:counts)
      expect(split[:statistic]).to include(boundary: 1000.0)
      expect([ split[:detail], halted.halt_reason, *StandardFlags::Plans.health_warnings ].join).not_to match(/\b60\b|%|of \d/)
    end

    it "shows the counts when the filter keeps every cell" do
      StandardFlags.config.count_filter = ->(counts, key:) { counts } # rubocop:disable Lint/UnusedBlockArgument
      id = all_hits(start)
      expect(check(id)).to have_attributes(status: :srm, counts: { hits: 60, misses: 0 })
      expect(check(id).detail).to start_with("60 of 60 units first seen in this stage were served on (100.00%, expected 10.00%)")
    end

    it "hides the counts when the filter raises" do
      StandardFlags.config.count_filter = ->(_counts, key:) { raise "filter down" } # rubocop:disable Lint/UnusedBlockArgument
      id = all_hits(start)
      expect(check(id)).to have_attributes(status: :srm, counts: nil)
    end

    it "filters every declared value, so an empty side is a cell too" do
      seen = []
      StandardFlags.config.count_filter = ->(counts, key:) { seen << [ key, counts ] && counts }
      id = all_hits(start)
      check(id)
      expect(seen).to eq([ [ :logged_checkout, { "on" => 60, "off" => 0 } ] ])
    end
  end

  describe "a rule with variant weights", registry: proc {
    instance_eval(&PlanHelpers::SPLIT_REGISTRY)
    mode :logged_gates, owner: "platform", preset: :sensor, unit: :account, log_exposure: true
  } do
    # A clean 10% stage whose percentage splits between on and sensor: half
    # its units are served the stored rollout value (on), so the rollout
    # share would read 5%, not 10%.
    it "passes, saying why, instead of reading the weights' split as a mismatch" do
      store.put_rule(:logged_gates, status: :paused, rollout_value: "on", variant_weights: { "on" => 5_000, "sensor" => 5_000 })
      id = start(:wide, :logged_gates)
      settle
      units("g", 4_000).each { |key| StandardFlags.evaluate(:logged_gates, for: for_account(key)) }
      StandardFlags::Memo.clear!
      served = store.first_seen_counts(rule_id: store.rule(:logged_gates).id, epoch: 1, since: Time.at(0))
      expect(served.fetch("on").fdiv(4_000)).to be_within(0.02).of(0.05) # what the old check tested against 10%
      target = StandardFlags::Plans::FlagTarget.new(:logged_gates, registry: StandardFlags.registry)
      verdict = described_class.new(run(id)).check(StandardFlags::Plans::Stage.new(run_id: id, plan: nil, target: target, index: 0,
                                                                                   bps: 0, started_at: run(id).stage_started_at))
      expect(verdict).to have_attributes(status: :pass, counts: nil,
                                         detail: "not applicable: the rule splits its percentage by variant weights, so a " \
                                                 "served value doesn't say whether a unit is in it")
      travel 3_601
      expect(actions(tick!)).to eq([ :advanced ])
    end
  end

  describe "a default that serves the rollout value outside the percentage", registry: proc {
    instance_eval(&PlanHelpers::SPLIT_REGISTRY)
    flag :ios_checkout, owner: "payments", remove_by: "2099-01-01", final: true, unit: :account, log_exposure: true,
                        expose: [ :web ], platform_default: { ios: true }
    mode :logged_gates, owner: "platform", preset: :sensor, unit: :account, log_exposure: true, default: :on
  } do
    def verdict_for(id, key)
      target = StandardFlags::Plans::FlagTarget.new(key, registry: StandardFlags.registry)
      described_class.new(run(id)).check(StandardFlags::Plans::Stage.new(run_id: id, plan: nil, target: target, index: 0, bps: 0,
                                                                         started_at: run(id).stage_started_at))
    end

    # A clean 10% stage with only iOS traffic: every unit outside the
    # percentage is served on by platform_default, so all read as hits.
    it "passes, naming the platform default, instead of reading every iOS unit as a hit" do
      id = start(:wide, :ios_checkout)
      settle
      units("i", 1_000).each { |key| StandardFlags.on?(:ios_checkout, for: for_account(key, client: { platform: "ios" })) }
      StandardFlags::Memo.clear!
      expect(store.first_seen_counts(rule_id: store.rule(:ios_checkout).id, epoch: 1, since: Time.at(0))).to eq("on" => 1_000)
      expect(verdict_for(id, :ios_checkout)).to have_attributes(
        status: :pass, counts: nil,
        detail: "not applicable: units outside the percentage are served on too (its code default for ios), so a served " \
                "value doesn't say whether a unit is in it"
      )
      travel 3_601
      expect(actions(tick!)).to eq([ :advanced ])
    end

    it "passes, naming the code default, when default: is the rollout value" do
      store.put_rule(:logged_gates, status: :paused, rollout_value: "on")
      id = start(:wide, :logged_gates)
      expect(verdict_for(id, :logged_gates).detail).to include("served on too (its code default)")
    end

    it "still tests when a fallthrough value serves another value, whatever the default" do
      store.put_rule(:logged_gates, status: :paused, rollout_value: "on", fallthrough_value: "off")
      id = start(:wide, :logged_gates)
      expect(verdict_for(id, :logged_gates).detail).to start_with("0 of 0 units first seen")
    end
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
