require "spec_helper"

# A halted plan checks no guards, so nothing but the plan may set its flag
# running again: Start, a same-epoch Restart and RestoreTarget are refused
# (Plans.halted_guard!), and Restore skips the flag. The plan's own steps
# pass by the run they drive (ResumePlan starts its paused flag; StartPlan
# supersedes a halted run), whoever the actor is. A running plan's target
# may still start: its tick checks it.
RSpec.describe StandardFlags::Plans, ".halted_guard!", :plans, registry: proc {
  instance_eval(&PlanHelpers::REGISTRY)
  flag :tracked_checkout, owner: "payments", remove_by: "2027-01-01", final: true, unit: :account, log_exposure: true
} do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }
  let(:person) { StandardFlags::Actor.system("oncall") }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    StandardFlags.config.error_reporter = ->(*) { nil }
    travel_to Time.utc(2026, 12, 1, 9)
  end

  def start_plan(plan = :quick)
    op!(plan_ops::StartPlan, plan, target: :tracked_checkout).value[:run][:id]
  end

  def halted_plan
    start_plan.tap { |run_id| op!(plan_ops::HaltPlan, run_id, cause: :harm) }
  end

  def rule = store.rule(:tracked_checkout)

  describe "Start" do
    it "is refused while a halted plan targets the flag, which stays paused and halted (review P1)" do
      run_id = halted_plan
      result = op(plan_ops::Start, :tracked_checkout)
      expect(result.code).to eq(:plan_active)
      expect(result.errors.first).to eq("plan :quick (run #{run_id}) is halted on flag:tracked_checkout and checks no guards " \
                                        "while halted, so a start would serve its rollout unwatched; resume the plan " \
                                        "(ResumePlan), which restarts the flag with its guards checked, or cancel the plan " \
                                        "(CancelPlan) first")
      expect([ rule.status, current_run(run_id).status ]).to eq(%w[paused halted])
    end

    it "goes through once the plan is cancelled" do
      run_id = halted_plan
      op!(plan_ops::CancelPlan, run_id)
      op!(plan_ops::Start, :tracked_checkout)
      expect(rule.status).to eq("running")
    end

    it "goes through while a running plan targets the flag, and the tick finds no drift" do
      run_id = start_plan
      op!(plan_ops::Pause, :tracked_checkout)
      op!(plan_ops::Start, :tracked_checkout)
      tick!
      expect([ rule.status, current_run(run_id).status ]).to eq(%w[running running])
    end

    it "is refused when the plan runs can't be read" do
      start_plan
      op!(plan_ops::Pause, :tracked_checkout)
      allow(described_class.store).to receive(:runs).and_raise(StandardFlags::Runtime::StoreError, "plan run list failed")
      expect(op(plan_ops::Start, :tracked_checkout).code).to eq(:store_error)
      expect(rule.status).to eq("paused")
    end
  end

  describe "the plan's own steps" do
    it "lets ResumePlan start its paused flag, whoever runs it (review P2)" do
      run_id = halted_plan
      plan_ops::ResumePlan.call(run_id, actor: person, reason: "fixed").then { |result| expect(result).to be_success }
      expect([ rule.status, rule.percentage_bps, current_run(run_id).status ]).to eq([ "running", 500, "running" ])
    end

    it "lets StartPlan supersede a halted plan and start its paused flag" do
      run_id = halted_plan
      new_id = start_plan
      expect(current_run(run_id).status).to eq("superseded")
      expect([ rule.status, current_run(new_id).status ]).to eq(%w[running running])
    end

    it "lets nothing else through while a plan operation runs on another run" do
      run_id = halted_plan
      described_class.driving do
        described_class.drive!(StandardFlags::Plans::Run.build(id: "other", plan: "quick", target_type: "flag",
                                                               target_key: "tracked_checkout", status: "running"))
        expect(op(plan_ops::Start, :tracked_checkout).code).to eq(:plan_active)
      end
      expect(current_run(run_id).status).to eq("halted")
    end
  end

  describe "Restart in the same epoch" do
    it "gets the same refusal, naming a restart" do
      halted_plan
      expect(op(plan_ops::Restart, :tracked_checkout).errors.first).to include("so a restart would serve its rollout unwatched")
    end
  end

  describe "Restore" do
    let(:trail) { RestoreHelpers::RecordingTrail.new }

    before { trail }
    after { trail.stop }

    def restore(at, **options)
      plan_ops::Restore.call(at: at, reason: "bad change", trail: trail, **options)
    end

    it "skips a flag a halted plan targets, with a note, and leaves it paused" do
      run_id = halted_plan
      at = Time.now.utc
      travel 60
      result = restore(at, keys: %w[tracked_checkout], apply: true)
      entry = result.value[:entries].find { |e| e[:target] == "tracked_checkout" }
      expect(entry).to eq(target: "tracked_checkout", status: "skipped", changes: [],
                          notes: [ "plan :quick (run #{run_id}) is halted on it; skipped (cancel the plan first)" ])
      expect(rule.status).to eq("paused")
    end

    it "skips a flag a running plan targets" do
      run_id = start_plan
      at = Time.now.utc
      travel 60
      op!(plan_ops::Pause, :tracked_checkout)
      entry = restore(at, keys: %w[tracked_checkout], apply: true).value[:entries].first
      expect(entry).to include(status: "skipped", notes: [ "plan :quick (run #{run_id}) is running on it; skipped (cancel the plan first)" ])
      expect(rule.status).to eq("paused")
    end

    it "restores the flag once the plan is cancelled" do
      run_id = start_plan
      at = Time.now.utc
      travel 60
      op!(plan_ops::HaltPlan, run_id)
      op!(plan_ops::CancelPlan, run_id)
      entry = restore(at, keys: %w[tracked_checkout], apply: true).value[:entries].first
      expect(entry).to include(status: "applied", changes: [ "status paused → running" ])
      expect(rule.status).to eq("running")
    end

    it "fails when the plan runs can't be read, changing nothing" do
      start_plan
      at = Time.now.utc
      travel 60
      op!(plan_ops::Pause, :tracked_checkout)
      allow(described_class.store).to receive(:runs).and_raise(StandardFlags::Runtime::StoreError, "plan run list failed")
      expect(restore(at, keys: %w[tracked_checkout], apply: true).code).to eq(:store_error)
      expect(rule.status).to eq("paused")
    end

    it "RestoreTarget refuses to set the flag running under a halted plan (a plan started after the restore was planned)" do
      halted_plan
      result = StandardFlags::Operations::RestoreTarget.call(:tracked_checkout, actor: StandardFlags::Operations::Restore::ACTOR,
                                                                                reason: "restore", attributes: { status: "running" })
      expect(result.code).to eq(:plan_active)
      expect(result.errors.first).to include("so a restore would serve its rollout unwatched")
      expect(rule.status).to eq("paused")
    end
  end
end
