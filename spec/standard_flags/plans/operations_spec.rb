require "spec_helper"

RSpec.describe StandardFlags::Operations::PlanOperation, :plans, registry: PlanHelpers::REGISTRY do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }
  let(:audit_rows) { [] }
  let(:reports) { [] }
  let(:rollout) { PlanHelpers::Rollout.new("r1", population: 3) }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    StandardFlags.config.error_reporter = ->(error, context) { reports << [ error, context ] }
    PlanHelpers::ROLLOUTS["r1"] = rollout
    install_audit_rows
    travel_to Time.utc(2026, 12, 1, 9)
  end

  after { StandardFlags::Operations::Audit.reset! }

  def start(plan = :careful, **args)
    op(plan_ops::StartPlan, plan, **args)
  end

  def run_id(result)
    result.value[:run][:id]
  end

  describe "StartPlan" do
    it "returns the run, its plan and target" do
      result = start(target: :new_checkout)
      expect(result.value).to include(plan: "careful", target: "flag:new_checkout", revision: 0, superseded: nil,
                                      stages: [ 100, 1_000, 5_000, 10_000 ])
      expect(result.value[:run]).to include(id: "1", status: "running", stage_index: 0, stage_bps: 100,
                                            target: { type: "flag", key: "new_checkout" }, started_by: "system:spec")
    end

    it "takes { type:, key: } and a stage:" do
      result = start(:quick, target: { type: "flag", key: "new_checkout" }, stage: 1)
      expect(result.value[:run]).to include(stage_index: 1, stage_bps: 10_000)
      expect(store.rule(:new_checkout).percentage_bps).to eq(10_000)
    end

    it "refuses what it can't start, starting nothing" do
      codes = [
        start(:nope, target: :new_checkout), start(target: :nope), start(target: :old_banner),
        start(target: { type: :device, key: "1" }), start(target: { type: :rollout, key: "missing" }),
        start(target: 7), start(target: { type: :flag, key: " " }), start(target: :new_checkout, stage: 4),
        start(:canary, target: :new_checkout), start(target: :new_checkout, colour: 1), op(plan_ops::StartPlan, :careful),
        plan_ops::StartPlan.call(:careful, target: :new_checkout, actor: system_actor, reason: " "),
        plan_ops::StartPlan.call(:careful, target: :new_checkout, actor: system_actor, reason: "x", expected_revision: "1")
      ].map(&:code)
      expect(codes).to eq(%i[unknown_plan unknown_flag tombstoned_flag unknown_target unknown_target] + [ :invalid ] * 8)
      expect(start(:canary, target: :new_checkout).errors).to eq([ "plan :canary targets :rollout, not :flag" ])
      expect(StandardFlags::Plans.store.runs).to be_empty
    end

    it "needs an actor allowed flags:ramp on the plan" do
      user = OperationHelpers::User.new(7)
      expect(plan_ops::StartPlan.call(:careful, target: :new_checkout, actor: user, reason: "x").code).to eq(:unauthorized)
      expect(plan_ops::StartPlan.call(:careful, target: :new_checkout, reason: "x").code).to eq(:actor_missing)
      seen = []
      StandardFlags.config.authorize = ->(actor, scope, key) { seen << [ actor, scope, key ] }
      plan_ops::StartPlan.call(:careful, target: :new_checkout, actor: user, reason: "x")
      expect(seen.first).to eq([ user, "flags:ramp", "plan:careful" ])
      StandardFlags.config.authorize = ->(*) { raise "policy down" }
      expect(plan_ops::StartPlan.call(:careful, target: :new_checkout, actor: user, reason: "x").code).to eq(:unauthorized)
      expect(reports.map { |error, _| error.message }).to include("policy down")
    end

    it "never ramps a target down" do
      store.put_rule(:new_checkout, status: :running, percentage_bps: 2_000)
      expect(start(target: :new_checkout).errors)
        .to eq([ "flag:new_checkout already serves 20%; a plan never ramps down, so pass a stage: at or above it" ])
      expect(start(target: :new_checkout, stage: 2)).to be_success
    end

    it "needs sample: for min_sample: on a flag, which has no population" do
      StandardFlags.define do
        instance_eval(&OperationHelpers::REGISTRY)
        plan :counted, stages: [ 100, 10_000 ], bake: 60, min_sample: 5
      end
      expect(start(:counted, target: :new_checkout).errors.first).to include("has min_sample: but no sample:")
    end

    it "fails as the flag operation does, and leaves nothing behind" do
      set_env("STANDARD_FLAGS_NEW_CHECKOUT" => "on")
      result = start(target: :new_checkout)
      expect(result.code).to eq(:pinned_by_env)
      expect(result.errors.first).to start_with("ramp :new_checkout failed: flag :new_checkout is pinned by STANDARD_FLAGS_NEW_CHECKOUT")
      expect(StandardFlags::Plans.store.runs).to be_empty
      StandardFlags.config.runtime_rules = false
      StandardFlags.config.runtime_store = nil
      StandardFlags.config.plan_store = StandardFlags::Plans::MemoryStore.new
      expect(start(target: :global_banner).code).to eq(:runtime_rules_off)
    end

    it "refuses a second running plan on a target, and supersedes a halted one" do
      first = run_id(start(target: :new_checkout))
      expect(start(:quick, target: :new_checkout).code).to eq(:plan_active)
      op!(plan_ops::HaltPlan, first, action: :hold)
      second = start(:quick, target: :new_checkout, stage: 0)
      expect(second.value[:superseded]).to eq(first)
      expect(current_run(first).status).to eq("superseded")
      expect(op(plan_ops::ResumePlan, first).code).to eq(:invalid)
      expect(StandardFlags::Plans.store.runs(statuses: %w[running]).map(&:id)).to eq([ run_id(second) ])
    end

    it "answers :plan_active when the store finds an active run at insert" do
      start(target: :new_checkout)
      allow(StandardFlags::Plans::MemoryStore::Transaction).to receive(:new).and_wrap_original do |original, *args|
        original.call(*args).tap { |tx| allow(tx).to receive(:active_run).and_return(nil) }
      end
      expect(start(:quick, target: :new_checkout).errors).to eq([ "flag:new_checkout already has a running plan" ])
    end
  end

  describe "a record target" do
    it "drives the app's record through apply_bps!, and counts its population" do
      start(:canary, target: { type: :rollout, key: "r1" })
      expect(rollout.calls).to eq([ [ :apply, 100, "system:spec" ] ])
      healthy!
      travel 3_601
      expect(tick![:runs].first).to include(action: :thin, detail: "3 units of 10")
      rollout.population = 10
      expect(actions(tick!)).to eq([ :advanced ])
      expect(rollout.bps).to eq(1_000)
    end

    it "halts it through halt!, resumes it through apply_bps!, and audits its salt" do
      id = run_id(start(:canary, target: { type: :rollout, key: "r1" }))
      op!(plan_ops::HaltPlan, id)
      expect(rollout).to be_halted
      op!(plan_ops::ResumePlan, id)
      expect(rollout.calls.last).to eq([ :apply, 100, "system:spec" ])
      started = audit_rows.find { |event, _| event == "standard_flags.plan.started" }.last
      expect(started).to include(target: { type: "rollout", key: "r1" }, key: nil, salt: "rollout-r1")
    end

    it "pauses on a thin hold when the plan says so" do
      start(:canary, target: { type: :rollout, key: "r1" })
      healthy!
      travel 2 * 3_601
      expect(actions(tick!)).to eq([ :halted ])
      expect(rollout).to be_halted
      expect(StandardFlags::Plans.store.runs.first).to have_attributes(halt_action: "pause", halt_cause: "thin")
    end

    it "keeps the run unwritten when the record refuses" do
      rollout.fail_apply = true
      result = start(:canary, target: { type: :rollout, key: "r1" })
      expect(result.code).to eq(:error)
      expect(result.errors).to eq([ "start_plan failed: IOError" ])
      expect(StandardFlags::Plans.store.runs).to be_empty
    end

    it "checks the record answers the adapter's questions" do
      PlanHelpers::ROLLOUTS["bare"] = Object.new
      expect(start(:canary, target: { type: :rollout, key: "bare" }).errors.first)
        .to eq("rollout:bare doesn't answer current_bps, apply_bps!, halt!, salt, population")
      rollout.instance_variable_set(:@bps, 20_000)
      expect(start(:canary, target: { type: :rollout, key: "r1" }).errors.first).to include("current_bps must be 0..10000")
    end

    it "treats a bad population as no sample" do
      start(:canary, target: { type: :rollout, key: "r1" })
      rollout.population = -1
      healthy!
      travel 3_601
      expect(tick![:runs].first).to include(action: :thin, detail: "no sample of 10")
      expect(reports.map { |error, _| error.message }).to eq([ "plan :canary sample failed: StandardFlags::Error" ])
    end
  end

  describe "AdvancePlan, HaltPlan and ResumePlan" do
    let!(:id) { run_id(start(target: :new_checkout)) }

    it "check the run's status and revision" do
      expect(op(plan_ops::ResumePlan, id).errors).to eq([ "plan run 1 is running; resume_plan needs it halted" ])
      codes = [ op(plan_ops::AdvancePlan, id, expected_revision: 3), op(plan_ops::AdvancePlan, "99"),
                op(plan_ops::HaltPlan, id, action: :stop), op(plan_ops::HaltPlan, id, cause: :boredom) ].map(&:code)
      expect(codes).to eq(%i[stale_revision unknown_run invalid invalid])
      op!(plan_ops::HaltPlan, id, expected_revision: 0)
      expect([ op(plan_ops::HaltPlan, id).code, op(plan_ops::AdvancePlan, id).code ]).to eq(%i[invalid invalid])
    end

    it "let a person advance without waiting, to completion" do
      3.times { op!(plan_ops::AdvancePlan, id) }
      expect(store.rule(:new_checkout).percentage_bps).to eq(10_000)
      result = op!(plan_ops::AdvancePlan, id)
      expect(result.value).to include(completed: true)
      expect(result.value[:run]).to include(status: "completed")
      expect(op(plan_ops::AdvancePlan, id).code).to eq(:invalid)
    end

    it "advance and cancel a run whose plan was removed from the code, on its own stages, but won't resume it" do
      StandardFlags.define { instance_eval(&OperationHelpers::REGISTRY) }
      expect(op!(plan_ops::AdvancePlan, id).value[:run]).to include(stage_bps: 1_000)
      op!(plan_ops::HaltPlan, id, action: :hold)
      expect(op(plan_ops::ResumePlan, id).code).to eq(:unknown_plan)
      expect(op!(plan_ops::CancelPlan, id).value[:run]).to include(status: "cancelled")
    end

    it "report a store failure as :store_error" do
      allow(StandardFlags::Plans.store).to receive(:write).and_raise(StandardFlags::Runtime::StoreError.new("plan write failed: X"))
      expect(op(plan_ops::AdvancePlan, id).code).to eq(:store_error)
      expect(reports.map { |error, _| error.message }).to eq([ "plan write failed: X" ])
    end

    it "resume a hold without touching a target already on its stage" do
      op!(plan_ops::HaltPlan, id, action: :hold)
      expect { op!(plan_ops::ResumePlan, id) }.not_to(change { audit_rows.count { |event, _| event.start_with?("standard_flags.flag.") } })
      resumed = audit_rows.last.last
      expect(resumed).to include(halted: { halt_action: "hold", halt_cause: "manual", halt_reason: "spec" })
    end
  end

  describe "the run's schedule, kept from StartPlan (review P5)" do
    let!(:id) { run_id(start(target: :new_checkout, stage: 2)) }

    def edit_careful(**attributes)
      StandardFlags.define do
        instance_eval(&OperationHelpers::REGISTRY)
        plan :careful, stages: [ 100, 1_000, 2_000, 3_000, 10_000 ], bake: 60,
                       sample: ->(_stage) { PlanHelpers::METRICS[:sample] }, **attributes
      end
    end

    it "is stored on the run and in its started row" do
      expect(current_run(id)).to have_attributes(stages: [ 100, 1_000, 5_000, 10_000 ], bake_seconds: 3_600.0, min_sample: 50)
      expect(audit_rows.last.last).to include(stages: [ 100, 1_000, 5_000, 10_000 ], bake_seconds: 3_600.0, min_sample: 50)
    end

    it "is what advances, so editing the template can't ramp a run down or skip" do
      edit_careful
      op!(plan_ops::AdvancePlan, id)
      expect(store.rule(:new_checkout).percentage_bps).to eq(10_000)
      expect(current_run(id)).to have_attributes(stage_index: 3, stage_bps: 10_000)
    end

    it "keeps its bake and min_sample through an edit" do
      edit_careful(min_sample: 5)
      healthy!(sample: 20)
      travel 61
      expect(tick![:runs].first).to include(action: :baking, detail: "61s of 3600s")
      travel 3_600
      expect(tick![:runs].first).to include(action: :thin, detail: "20 units of 50")
    end
  end

  describe "CancelPlan" do
    let!(:id) { run_id(start(target: :new_checkout)) }

    it "ends a running plan, leaving the flag as it is, audited" do
      result = op!(plan_ops::CancelPlan, id)
      expect(result.value[:run]).to include(status: "cancelled", cancelled_at: "2026-12-01T09:00:00.000000Z")
      expect(store.rule(:new_checkout)).to have_attributes(status: "running", percentage_bps: 100)
      expect(audit_rows.last).to match([ "standard_flags.plan.cancelled", include(salt: store.rule(:new_checkout).salt, after: include(status: "cancelled")) ])
    end

    it "ends a halted plan, frees the target, and is final" do
      op!(plan_ops::HaltPlan, id)
      op!(plan_ops::CancelPlan, id)
      expect(store.rule(:new_checkout).status).to eq("paused")
      expect(start(:quick, target: :new_checkout).value[:superseded]).to be_nil
      expect([ op(plan_ops::CancelPlan, id).code, op(plan_ops::ResumePlan, id).code ]).to eq(%i[invalid invalid])
    end

    it "cancels a run whose record is gone" do
      rollout_run = run_id(start(:canary, target: { type: :rollout, key: "r1" }))
      PlanHelpers::ROLLOUTS.clear
      expect(op!(plan_ops::CancelPlan, rollout_run).value[:run]).to include(status: "cancelled")
    end
  end

  describe "authorisation on the target (review L7)" do
    let(:asked) { [] }

    before { StandardFlags.config.authorize = ->(actor, scope, key) { asked << [ scope, key ] && actor.is_a?(StandardFlags::Actor) } }

    it "asks for the plan, then the record as \"<type>:<key>\"" do
      op!(plan_ops::StartPlan, :canary, target: { type: :rollout, key: "r1" })
      expect(asked).to eq([ [ "flags:ramp", "plan:canary" ], [ "flags:ramp", "rollout:r1" ] ])
      StandardFlags.config.authorize = ->(_actor, _scope, key) { key != "rollout:r2" }
      PlanHelpers::ROLLOUTS["r2"] = PlanHelpers::Rollout.new("r2")
      expect(plan_ops::StartPlan.call(:canary, target: { type: :rollout, key: "r2" }, actor: OperationHelpers::User.new(7), reason: "x").errors)
        .to eq([ "OperationHelpers::User:7 may not flags:ramp \"rollout:r2\"" ])
    end

    it "asks for the flag key for a flag target, for every operation" do
      id = run_id(start(target: :new_checkout))
      asked.clear
      op!(plan_ops::CancelPlan, id)
      expect(asked).to eq([ [ "flags:ramp", "plan:careful" ], [ "flags:ramp", :new_checkout ] ])
    end
  end

  describe "a flag target's start (review L6)" do
    it "reads what a paused rule serves, not its stored percentage (P8)" do
      store.put_rule(:new_checkout, status: :paused, percentage_bps: 3_000)
      expect(start(target: :new_checkout)).to be_success
      expect(store.rule(:new_checkout)).to have_attributes(status: "running", percentage_bps: 100)
    end

    it "refuses a rule whose fallthrough already serves the rollout value to everyone (P9)" do
      store.put_rule(:new_checkout, status: :running, fallthrough_value: "on")
      expect(start(target: :new_checkout).errors)
        .to eq([ "flag:new_checkout already serves on to every unit through its fallthrough value; clear it " \
                 "(SetValue value: nil) before starting or resuming a plan" ])
      store.put_rule(:new_checkout, fallthrough_value: "off")
      expect(start(target: :new_checkout)).to be_success
    end
  end

  describe "a flag target's start after a racing write (review L2)" do
    # Runs `race` (as a person, once) when the plan's first Start is called,
    # as if it had committed after StartPlan read the rule.
    def race_start(&race)
      raced = false
      allow(StandardFlags::Operations::Start).to receive(:call).and_wrap_original do |original, *args, **options|
        unless raced
          raced = true
          race.call(original)
        end
        original.call(*args, **options)
      end
    end

    before { store.put_rule(:new_checkout, status: :paused, percentage_bps: 500) }

    it "carries on when another Start set the rule running at the stage after StartPlan read it" do
      race_start { |original| original.call(:new_checkout, actor: system_actor, reason: "a person") }
      expect(start(:quick, target: :new_checkout)).to be_success
      expect(store.rule(:new_checkout)).to have_attributes(status: "running", percentage_bps: 500)
    end

    it "refuses (:target_drift) when the racing write left the rule anywhere else" do
      race_start do |original|
        op!(plan_ops::Ramp, :new_checkout, bps: 700)
        original.call(:new_checkout, actor: system_actor, reason: "a person")
      end
      result = start(:quick, target: :new_checkout)
      expect([ result.code, result.errors.first ]).to match([ :target_drift, include("flag:new_checkout was changed outside the plan") ])
      expect(StandardFlags::Plans.store.runs(limit: 5)).to be_empty
      expect(store.rule(:new_checkout)).to have_attributes(status: "running", percentage_bps: 700)
    end
  end

  describe StandardFlags::Plans do
    it "uses the configured plan store, else one MemoryStore per runtime MemoryStore" do
      first = described_class.store
      expect(described_class.store).to equal(first)
      StandardFlags.config.runtime_store = StandardFlags::Runtime::MemoryStore.new
      expect(described_class.store).not_to equal(first)
      custom = StandardFlags::Plans::MemoryStore.new
      StandardFlags.config.plan_store = custom
      expect(described_class.store).to equal(custom)
    end

    it "lists runs newest first, by status and plan" do
      start(target: :new_checkout)
      start(:quick, target: :phone_login)
      store = described_class.store
      expect(store.runs.map(&:plan)).to eq(%w[quick careful])
      expect(store.runs(plan: :careful).size).to eq(1)
      expect(store.runs(statuses: [ "halted" ])).to be_empty
      expect(store).to be_ready
    end

    it "runs PlanTickJob" do
      start(target: :new_checkout)
      expect(described_class).to receive(:tick!).and_call_original
      StandardFlags::PlanTickJob.perform_now
    end
  end
end
