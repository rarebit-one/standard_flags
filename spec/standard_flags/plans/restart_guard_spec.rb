require "spec_helper"

# A plan's evidence is its target's units. Restart(fresh: true) re-salts
# them, so it is refused while a running or halted plan targets the flag; a
# halted plan checks no guards, so a same-epoch restart under it is refused
# too. A running plan's tick still checks the target, so a same-epoch
# restart under it goes through.
RSpec.describe StandardFlags::Operations::Restart, ".call", :plans, registry: proc {
  instance_eval(&PlanHelpers::REGISTRY)
  flag :tracked_checkout, owner: "payments", remove_by: "2027-01-01", final: true, unit: :account, log_exposure: true
} do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    StandardFlags.config.error_reporter = ->(*) { nil }
    travel_to Time.utc(2026, 12, 1, 9)
  end

  def start_plan
    op!(plan_ops::StartPlan, :quick, target: :tracked_checkout).value[:run][:id]
  end

  def rule
    store.rule(:tracked_checkout)
  end

  describe "fresh: true" do
    it "is refused while a running plan targets the flag, naming the plan" do
      run_id = start_plan
      op!(plan_ops::Pause, :tracked_checkout) # a person's pause the tick hasn't seen yet
      salt = rule.salt
      result = op(described_class, :tracked_checkout, fresh: true)
      expect(result.code).to eq(:plan_active)
      expect(result.errors.first).to include("plan :quick (run #{run_id}) is running on flag:tracked_checkout", "re-salt",
                                             "CancelPlan")
      expect([ rule.status, rule.exposure_epoch, rule.salt ]).to eq([ "paused", 1, salt ])
    end

    it "is refused while a halted plan targets the flag" do
      run_id = start_plan
      op!(plan_ops::HaltPlan, run_id, cause: :harm)
      expect(rule.status).to eq("paused")
      result = op(described_class, :tracked_checkout, fresh: true)
      expect(result.code).to eq(:plan_active)
      expect(result.errors.first).to include("is halted", "CancelPlan")
      expect(rule.exposure_epoch).to eq(1)
    end

    it "goes through once the plan is cancelled" do
      run_id = start_plan
      op!(plan_ops::HaltPlan, run_id)
      op!(plan_ops::CancelPlan, run_id)
      expect(op!(described_class, :tracked_checkout, fresh: true).value).to include(fresh: true, epoch: 2)
    end

    it "goes through once the plan has completed" do
      run_id = start_plan
      travel(601)
      tick!
      travel(601)
      tick!
      expect(current_run(run_id).status).to eq("completed")
      op!(plan_ops::Pause, :tracked_checkout)
      expect(op!(described_class, :tracked_checkout, fresh: true).value).to include(epoch: 2)
    end
  end

  describe "in the same epoch" do
    it "is refused while a halted plan targets the flag, pointing to ResumePlan for a paused flag" do
      run_id = start_plan
      op!(plan_ops::HaltPlan, run_id, cause: :harm)
      result = op(described_class, :tracked_checkout)
      expect(result.code).to eq(:plan_active)
      expect(result.errors.first).to include("checks no guards while halted", "ResumePlan", "CancelPlan")
      expect(rule.status).to eq("paused")

      op!(plan_ops::ResumePlan, run_id)
      expect([ rule.status, rule.percentage_bps, current_run(run_id).status ]).to eq([ "running", 500, "running" ])
    end

    it "is refused for a stopped flag a halted plan holds, pointing to CancelPlan only" do
      run_id = start_plan
      op!(plan_ops::Stop, :tracked_checkout, serve: false)
      tick!
      expect(current_run(run_id).halt_cause).to eq("drift")
      result = op(described_class, :tracked_checkout)
      expect(result.code).to eq(:plan_active)
      expect(result.errors.first).to include("CancelPlan")
      expect(result.errors.first).not_to include("ResumePlan")

      op!(plan_ops::CancelPlan, run_id)
      expect(op!(described_class, :tracked_checkout).value).to include(fresh: false, epoch: 1)
    end

    it "goes through while a running plan targets the flag, and the tick finds no drift" do
      run_id = start_plan
      op!(plan_ops::Pause, :tracked_checkout)
      expect(op!(described_class, :tracked_checkout).value).to include(fresh: false, epoch: 1)
      tick!
      expect(current_run(run_id).status).to eq("running")
    end
  end

  it "is refused when the plan runs can't be read" do
    start_plan
    op!(plan_ops::Pause, :tracked_checkout)
    allow(StandardFlags::Plans.store).to receive(:runs).and_raise(StandardFlags::Runtime::StoreError, "plan run list failed")
    expect(op(described_class, :tracked_checkout, fresh: true).code).to eq(:store_error)
    expect(rule.exposure_epoch).to eq(1)
  end
end
