require "spec_helper"

# A plan never undoes a change a person made to its target outside the plan
# (a Pause, a Stop, a hand ramp): the tick holds instead, and a person's
# AdvancePlan refuses.
RSpec.describe StandardFlags::Operations::AdvancePlan, :plans, registry: PlanHelpers::REGISTRY do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }
  let(:audit_rows) { [] }
  let(:reports) { [] }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    StandardFlags.config.error_reporter = ->(error, context) { reports << [ error, context ] }
    install_audit_rows
    travel_to Time.utc(2026, 12, 1, 9)
  end

  after { StandardFlags::Operations::Audit.reset! }

  def rule = store.rule(:new_checkout)

  def start(plan = :quick, **args)
    op!(plan_ops::StartPlan, plan, target: :new_checkout, **args).value[:run][:id]
  end

  describe "the tick, when a person paused the flag outside the plan (review P1)" do
    let!(:run_id) { start }

    before do
      op!(plan_ops::Pause, :new_checkout)
      travel 601
    end

    it "holds the plan instead of starting the flag again" do
      expect(actions(tick!)).to eq([ :halted ])
      expect(rule).to have_attributes(status: "paused", percentage_bps: 500)
      expect(current_run(run_id)).to have_attributes(status: "halted", halt_action: "hold", halt_cause: "drift",
                                                     halt_reason: "flag:new_checkout is paused at 5%, not running at 5% " \
                                                                  "(stage 1); it was changed outside the plan")
    end

    it "records what it saw and alerts" do
      tick!
      expect(audit_rows.last.last).to include(cause: :drift, action: :hold,
                                              evidence: { observed: { status: "paused", percentage_bps: 500 } })
      expect(reports.map(&:first)).to contain_exactly(an_instance_of(StandardFlags::Plans::Halted))
    end
  end

  it "holds, even mid-bake, when a person stopped the flag (review P6)" do
    run_id = start
    op!(plan_ops::Stop, :new_checkout, serve: false)
    travel 60
    expect(actions(tick!)).to eq([ :halted ])
    expect(current_run(run_id).halt_reason).to start_with("flag:new_checkout is stopped at 5%")
    expect(rule.status).to eq("stopped")
  end

  it "holds rather than ramp down a flag a person ramped past the stage (review P2)" do
    run_id = start(:careful)
    healthy!
    op!(plan_ops::Ramp, :new_checkout, bps: 8_000)
    travel 3_601
    expect(actions(tick!)).to eq([ :halted ])
    expect(rule.percentage_bps).to eq(8_000)
    expect(current_run(run_id).halt_cause).to eq("drift")
  end

  it "holds when an app record moved off its stage" do
    rollout = PlanHelpers::ROLLOUTS["r1"] = PlanHelpers::Rollout.new("r1")
    op!(plan_ops::StartPlan, :canary, target: { type: :rollout, key: "r1" })
    rollout.apply_bps!(0, actor: "ops")
    expect(actions(tick!)).to eq([ :halted ])
    expect(StandardFlags::Plans.store.runs.first.halt_reason).to eq("rollout:r1 serves 0%, not 1% (stage 1); it was changed outside the plan")
  end

  it "refuses a person's advance on a drifted target" do
    run_id = start
    op!(plan_ops::Pause, :new_checkout)
    result = op(described_class, run_id)
    expect(result.code).to eq(:target_drift)
    expect(rule.status).to eq("paused")
  end

  it "refuses to complete on a drifted target too" do
    run_id = start(:quick, stage: 1)
    op!(plan_ops::Ramp, :new_checkout, bps: 9_000)
    expect(op(described_class, run_id).code).to eq(:target_drift)
  end

  describe "resuming after a drift" do
    it "puts a paused flag back on the stage, when a person resumes the plan" do
      run_id = start
      op!(plan_ops::Pause, :new_checkout)
      tick!
      op!(plan_ops::ResumePlan, run_id)
      expect(rule).to have_attributes(status: "running", percentage_bps: 500)
      expect(current_run(run_id).status).to eq("running")
    end

    it "refuses to ramp a target down to the stage" do
      run_id = start(:careful)
      op!(plan_ops::Ramp, :new_checkout, bps: 8_000)
      tick!
      result = op(plan_ops::ResumePlan, run_id)
      expect(result.code).to eq(:target_drift)
      expect(result.errors.first).to end_with("a plan never ramps down, so cancel it or bring the target back to the stage first")
    end
  end

  describe "a fallthrough set to the rollout value (review L3)" do
    it "holds the plan, saying the flag serves everyone" do
      run_id = start
      op!(plan_ops::SetValue, :new_checkout, value: true)
      expect(actions(tick!)).to eq([ :halted ])
      expect(current_run(run_id)).to have_attributes(halt_cause: "drift", halt_action: "hold",
                                                     halt_reason: "flag:new_checkout serves on to every unit through its " \
                                                                  "fallthrough value, not running at 5% (stage 1); it was " \
                                                                  "changed outside the plan")
      expect(audit_rows.last.last[:evidence]).to eq(observed: { status: "running", percentage_bps: 500, fallthrough_value: "on" })
    end

    it "refuses AdvancePlan, and ResumePlan until it is cleared" do
      run_id = start
      op!(plan_ops::SetValue, :new_checkout, value: true)
      expect(op(described_class, run_id).code).to eq(:target_drift)
      tick!
      expect(op(plan_ops::ResumePlan, run_id).errors.first).to include("already serves on to every unit", "starting or resuming")
      op!(plan_ops::SetValue, :new_checkout, value: nil)
      op!(plan_ops::ResumePlan, run_id)
      expect(current_run(run_id).status).to eq("running")
    end

    it "is no drift when the fallthrough serves another value" do
      run_id = start
      op!(plan_ops::SetValue, :new_checkout, value: false)
      expect(actions(tick!)).to eq([ :baking ])
      expect(current_run(run_id).status).to eq("running")
    end
  end
end
