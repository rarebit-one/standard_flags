require "spec_helper"

# A plan operation checks its flag target (drift, what it serves) and then
# writes it. A change landing in between (an operator's emergency Pause,
# say) must never be undone: Ramp and Start expect the rule revision the
# checks read, so the write is refused as stale, the plan operation fails
# with :target_drift, and the tick holds the plan.
RSpec.describe StandardFlags::Plans::FlagTarget, "#apply_bps!", :plans, registry: PlanHelpers::REGISTRY do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    StandardFlags.config.error_reporter = ->(*) { nil }
    travel_to Time.utc(2026, 12, 1, 9)
  end

  def rule = store.rule(:new_checkout)

  # Runs the block (once) when the plan first calls `operation`, after its
  # checks and before its write.
  def between_check_and(operation, &change)
    changed = false
    allow(operation).to receive(:call).and_wrap_original do |original, *args, **options|
      unless changed
        changed = true
        change.call
      end
      original.call(*args, **options)
    end
  end

  def start_plan
    op!(plan_ops::StartPlan, :quick, target: :new_checkout).value[:run][:id]
  end

  describe "AdvancePlan" do
    it "refuses (:target_drift) when a Pause lands between its drift check and the Ramp, leaving the flag paused" do
      run_id = start_plan
      between_check_and(plan_ops::Ramp) { op!(plan_ops::Pause, :new_checkout) }
      result = op(plan_ops::AdvancePlan, run_id)
      expect([ result.code, result.errors.first ]).to match([ :target_drift, include("flag:new_checkout was changed outside the plan " \
                                                                                     "while it was moving to 100%") ])
      expect(rule).to have_attributes(status: "paused", percentage_bps: 500)
      expect(current_run(run_id)).to have_attributes(status: "running", stage_bps: 500)
    end
  end

  describe "the tick" do
    it "holds the plan for drift when a Pause lands between AdvancePlan's check and its write" do
      run_id = start_plan
      travel 601
      between_check_and(plan_ops::Ramp) { op!(plan_ops::Pause, :new_checkout) }
      expect(actions(tick!)).to eq([ :halted ])
      expect(current_run(run_id)).to have_attributes(status: "halted", halt_action: "hold", halt_cause: "drift", stage_bps: 500,
                                                     halt_reason: "flag:new_checkout is paused at 5%, not running at 5% " \
                                                                  "(stage 1); it was changed outside the plan")
      expect(rule.status).to eq("paused")
    end

    it "retries on the next tick when the change left the flag on its stage" do
      run_id = start_plan
      travel 601
      between_check_and(plan_ops::Ramp) { op!(plan_ops::SetDescription, :new_checkout, description: "checkout v2") }
      expect(tick![:runs].map { |run| run.slice(:action) }).to eq([ { action: :stale } ])
      expect(current_run(run_id)).to have_attributes(status: "running", stage_bps: 500)
      expect(actions(tick!)).to eq([ :completed ]).or eq([ :advanced ])
      expect(rule).to have_attributes(status: "running", percentage_bps: 10_000)
    end
  end

  describe "StartPlan" do
    it "refuses when a Stop lands between its checks and the Ramp, starting nothing" do
      between_check_and(plan_ops::Ramp) { op!(plan_ops::Stop, :new_checkout, serve: false) }
      result = op(plan_ops::StartPlan, :quick, target: :new_checkout)
      expect(result.code).to eq(:target_drift)
      expect(StandardFlags::Plans.store.runs(limit: 5)).to be_empty
      expect(rule.status).to eq("stopped")
    end
  end

  describe "ResumePlan" do
    it "refuses when a Ramp lands between its checks and the Start, leaving the plan halted" do
      run_id = start_plan
      op!(plan_ops::HaltPlan, run_id)
      between_check_and(plan_ops::Start) { op!(plan_ops::Ramp, :new_checkout, bps: 300) }
      result = op(plan_ops::ResumePlan, run_id)
      expect(result.code).to eq(:target_drift)
      expect(rule).to have_attributes(status: "paused", percentage_bps: 300)
      expect(current_run(run_id).status).to eq("halted")
    end
  end
end
