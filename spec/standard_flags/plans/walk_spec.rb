require "spec_helper"

# A plan's life on the in-memory stores, with the clock moved by hand (see
# PlanHelpers#walk_steps): every transition (start, advance, hold, halt,
# resume, complete) is one audited plan operation, and the flag operations
# it drives are audited too.
RSpec.describe StandardFlags::Plans, :plans, registry: PlanHelpers::REGISTRY do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }
  let(:audit_rows) { [] }
  let(:reports) { [] }
  let(:start_time) { Time.utc(2026, 12, 1, 9, 0, 0) }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    StandardFlags.config.error_reporter = ->(error, context) { reports << [ error, context ] }
    install_audit_rows
    travel_to start_time
  end

  after { StandardFlags::Operations::Audit.reset! }

  def plan_rows
    audit_rows.select { |event, _| event.start_with?("standard_flags.plan.") }
  end

  def rule
    store.rule(:new_checkout)
  end

  def run
    current_run(walk_run_id)
  end

  def start!(plan = :careful, target: :new_checkout, **args)
    op!(plan_ops::StartPlan, plan, target: target, **args).value[:run][:id]
  end

  describe "a walk through advance, hold, halt and resume" do
    it "starts at the first stage, ramping and starting the rule" do
      walk_to(:started)
      expect(rule).to have_attributes(status: "running", percentage_bps: 100)
      expect(run).to have_attributes(status: "running", stage_index: 0, stage_bps: 100, stage_started_at: start_time)
    end

    it "waits while the stage bakes, and while it is thin" do
      walk_to(:baking)
      expect(actions(last_tick)).to eq([ :baking ])
      instance_exec(&walk_steps[:thin])
      expect(last_tick[:runs]).to contain_exactly(include(action: :thin, detail: "10 units of 50"))
      expect(run.status).to eq("running")
    end

    it "holds a stage still thin after twice its bake, serving what it served" do
      walk_to(:held)
      expect(run).to have_attributes(status: "halted", halt_action: "hold", halt_cause: "thin", halted_at: Time.now.utc,
                                     halt_reason: "stage 1 (1%) is still thin after twice its bake: 10 units of 50")
      expect(rule).to have_attributes(status: "running", percentage_bps: 100)
    end

    it "alerts on the hold through the error reporter" do
      walk_to(:held)
      expect(reports.map(&:first)).to contain_exactly(an_instance_of(described_class::Halted))
      expect(reports.first.last).to include(plan: "careful", cause: "thin", action: "hold", target: "flag:new_checkout")
    end

    it "never resumes by itself" do
      walk_to(:still_held)
      expect(last_tick).to eq(skipped: false, runs: [])
      expect(run.status).to eq("halted")
    end

    it "resumes when a person says so, restarting the stage's bake" do
      walk_to(:resumed)
      expect(run).to have_attributes(status: "running", halt_cause: nil, halt_reason: nil, stage_started_at: Time.now.utc)
      travel 59 * 60
      expect(actions(tick!)).to eq([ :baking ])
    end

    it "advances once the stage has baked, sampled and passed its guards" do
      walk_to(:advanced)
      expect(actions(last_tick)).to eq([ :advanced ])
      expect(run).to have_attributes(stage_index: 1, stage_bps: 1_000, stage_started_at: Time.now.utc)
      expect(rule.percentage_bps).to eq(1_000)
    end

    it "pauses the flag when a guard trips mid-bake, so the code default serves" do
      walk_to(:tripped)
      expect(run).to have_attributes(halt_action: "pause", halt_cause: "harm",
                                     halt_reason: "guard :error_rate tripped: 20/100 = 20.00% (ceiling 5.00%; not sequential)")
      expect(rule.status).to eq("paused")
      expect(StandardFlags.evaluate(:new_checkout, for: for_account("acct-1")).rule_id).to be_nil
    end

    it "puts the rule back on its stage when resumed after a pause" do
      walk_to(:resumed_again)
      expect(rule).to have_attributes(status: "running", percentage_bps: 1_000)
      expect(run.status).to eq("running")
    end

    it "completes after the last stage, with one audit row per transition" do
      walk_to(:completed)
      expect(rule.percentage_bps).to eq(10_000)
      expect(run).to have_attributes(status: "completed", stage_index: 3, completed_at: Time.now.utc, lock_version: 8)
      expect(plan_rows.map { |event, _| event.split(".").last })
        .to eq(%w[started halted resumed advanced halted resumed advanced advanced completed])
    end

    it "names the actor of each transition: a person's, or the tick's system actor" do
      walk_to(:completed)
      expect(plan_rows.map { |_, row| row[:actor_label] })
        .to eq(%w[system:spec system:plan_tick system:spec system:plan_tick system:plan_tick system:spec] + [ "system:plan_tick" ] * 3)
      expect(plan_rows.map(&:last)).to all(include(plan: "careful", run_id: walk_run_id, target: { type: "flag", key: "new_checkout" },
                                                   key: "new_checkout", salt: rule.salt))
    end
  end

  describe "audit rows" do
    it "record what the tick acted on, counts only" do
      start!
      healthy!(sample: 77, trials: 300, events: 3)
      travel 61 * 60
      tick!
      advanced = plan_rows.find { |event, _| event == "standard_flags.plan.advanced" }.last
      expect(advanced).to include(before: include(stage_index: 0, stage_bps: 100), after: include(stage_index: 1, stage_bps: 1_000),
                                  revision: 1, reason: "stage baked, sampled and guarded")
      expect(advanced[:evidence]).to eq(
        sample: 77,
        verdicts: [ { guard: :error_rate, status: :pass, counts: { trials: 300, events: 3 },
                      detail: "3/300 = 1.00% (ceiling 5.00%; not sequential)", sequential: false } ],
        split_check: "not applicable: :new_checkout doesn't log exposures"
      )
    end

    it "come after the flag operations' own rows" do
      start!
      expect(audit_rows.map(&:first)).to eq(%w[standard_flags.flag.ramped standard_flags.flag.started standard_flags.plan.started])
      expect(audit_rows.first.last).to include(actor_label: "system:spec", key: "new_checkout",
                                               reason: "plan :careful (run 1) started at stage 1: spec")
    end
  end

  describe "the tick" do
    it "treats a raising guard as thin, and reports it once" do
      start!
      PlanHelpers::METRICS.delete(:counts)
      PlanHelpers::METRICS[:sample] = 500
      travel 61 * 60
      expect(tick![:runs].first).to include(action: :thin, detail: "guard :error_rate failed (KeyError)")
      tick!
      expect(reports.map { |error, _| error.message }).to eq([ "plan :careful guard :error_rate failed: KeyError" ])
    end

    it "holds when a raising guard outlasts twice the bake" do
      start!
      PlanHelpers::METRICS.delete(:counts)
      travel 2 * 3_601
      expect(actions(tick!)).to eq([ :halted ])
      expect(described_class.store.runs.first).to have_attributes(halt_cause: "thin", halt_action: "hold")
    end

    it "loses to a person's halt made after it read the run" do
      run_id = start!
      healthy!
      travel 61 * 60
      allow(described_class.store).to receive(:runs).and_wrap_original do |original, **kwargs|
        original.call(**kwargs).tap { op!(plan_ops::HaltPlan, run_id, action: :hold) }
      end
      expect(tick![:runs].first).to include(action: :stale, detail: start_with("stale_revision:"))
      expect(reports).to be_empty
      expect(current_run(run_id)).to have_attributes(status: "halted", halt_cause: "manual", stage_index: 0)
      expect(rule.percentage_bps).to eq(100)
    end

    it "holds a plan whose harm pause the target refuses, with the refusal, and reports it" do
      run_id = start!
      PlanHelpers::METRICS[:counts] = { trials: 100, events: 50 }
      set_env("STANDARD_FLAGS_NEW_CHECKOUT" => "on")
      expect(actions(tick!)).to eq([ :halted ])
      refusal = "pause :new_checkout failed: flag :new_checkout is pinned by STANDARD_FLAGS_NEW_CHECKOUT; unset it to change the flag here"
      expect(current_run(run_id)).to have_attributes(status: "halted", halt_action: "hold", halt_cause: "harm",
                                                     halt_reason: "guard :error_rate tripped: 50/100 = 50.00% (ceiling 5.00%; not sequential) " \
                                                                  "(pause refused: #{refusal})")
      expect(plan_rows.last.last[:evidence]).to include(pause_refused: refusal)
      expect(reports.map { |error, _| error.class }).to eq([ described_class::Halted ])
    end

    it "is single-flight: a tick started inside another is skipped" do
      start!
      inner = nil
      PlanHelpers::METRICS[:hook] = -> { inner ||= described_class.tick! }
      expect(actions(tick!)).to eq([ :baking ])
      expect(inner).to eq(skipped: true, runs: [])
    end

    it "reports ticks skipped again and again: a lock never given back stops every plan" do
      allow(described_class.store).to receive(:single_flight).and_return(:busy)
      2.times { tick! }
      expect(reports).to be_empty
      tick!
      expect(reports.map { |error, _| error.message }).to eq([ "plan tick skipped 3 times in a row: another tick holds the lock" ])
      12.times { tick! }
      expect(reports.size).to eq(2)
    end

    it "keeps a light heartbeat on each run, and the error that stops it" do
      run_id = start!
      expect(described_class.store).to receive(:touch_run).twice.and_call_original
      tick!
      travel 60
      tick!
      expect(current_run(run_id)).to have_attributes(last_checked_at: start_time, last_error: nil, lock_version: 0)
      StandardFlags.define { instance_eval(&OperationHelpers::REGISTRY) }
      tick!
      expect(current_run(run_id)).to have_attributes(last_checked_at: Time.now.utc, last_error: "plan :careful is not declared")
    end

    it "publishes plan_tick with the actions" do
      start!
      events = []
      subscriber = ActiveSupport::Notifications.subscribe("plan_tick.standard_flags") { |*, payload| events << payload }
      tick!
      expect(events).to eq([ { skipped: false, actions: { baking: 1 } } ])
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    it "skips a run whose plan is no longer declared, and reports it once" do
      PlanHelpers::ROLLOUTS["r1"] = PlanHelpers::Rollout.new("r1")
      start!(:canary, target: { type: :rollout, key: "r1" })
      start!(:quick)
      StandardFlags.define { instance_eval(&OperationHelpers::REGISTRY) }
      expect(tick![:runs].map { |result| result.slice(:target, :action, :detail) }).to contain_exactly(
        { target: "rollout:r1", action: :error, detail: "plan :canary is not declared" },
        { target: "flag:new_checkout", action: :error, detail: "plan :quick is not declared" }
      )
      tick!
      expect(reports.map { |error, _| error.message }).to contain_exactly(
        "plan :canary on rollout:r1 is stuck (plan :canary is not declared)",
        "plan :quick on flag:new_checkout is stuck (plan :quick is not declared)"
      )
    end

    it "skips a run whose target is gone, and reports it, and anything unexpected" do
      PlanHelpers::ROLLOUTS["r1"] = PlanHelpers::Rollout.new("r1")
      start!(:canary, target: { type: :rollout, key: "r1" })
      PlanHelpers::ROLLOUTS.clear
      expect(tick![:runs].first).to include(action: :error, detail: "rollout:r1 was not found")
      allow(described_class).to receive(:resolve_target).and_raise(IOError)
      expect(tick![:runs].first).to include(action: :error, detail: "IOError")
      expect(reports.map { |error, _| error.message })
        .to eq([ "plan :canary on rollout:r1 is stuck (rollout:r1 was not found)", "plan tick for run 1 failed: IOError" ])
    end

    it "holds on a split mismatch from any guard with name and check, keeping its counts" do
      srm = Struct.new(:name) do
        def check(_stage)
          StandardFlags::Plans::Verdict.new(guard: name, status: :srm, counts: { control: { trials: 90, events: 0 } },
                                            detail: "p < 0.001", sequential: true)
        end
      end
      StandardFlags.define do
        instance_eval(&OperationHelpers::REGISTRY)
        plan :split, stages: [ 100, 10_000 ], bake: 3_600, guards: [ srm.new(:split_check) ]
      end
      start!(:split)
      expect(actions(tick!)).to eq([ :halted ])
      expect(described_class.store.runs.first).to have_attributes(halt_cause: "srm", halt_action: "hold",
                                                                  halt_reason: "guard :split_check found a sample ratio mismatch: p < 0.001")
      expect(plan_rows.last.last[:evidence][:verdicts].first).to include(counts: { control: { trials: 90, events: 0 } }, sequential: true)
    end

    it "treats a guard that returns no Verdict as failing" do
      broken = Struct.new(:name) { def check(_stage) = :fine }.new(:broken)
      StandardFlags.define do
        instance_eval(&OperationHelpers::REGISTRY)
        plan :odd, stages: [ 100, 10_000 ], bake: 60, guards: [ broken ]
      end
      start!(:odd)
      travel 61
      expect(tick![:runs].first).to include(action: :thin, detail: "guard :broken failed (StandardFlags::Error)")
    end
  end

  describe "a halt" do
    it "publishes plan_halted, and reports only halts nobody asked for" do
      run_id = start!
      events = []
      subscriber = ActiveSupport::Notifications.subscribe("plan_halted.standard_flags") { |*, payload| events << payload }
      op!(plan_ops::HaltPlan, run_id)
      expect(events).to eq([ { plan: "careful", run_id: run_id, target: "flag:new_checkout", action: :pause, cause: :manual,
                               reason: "spec", actor: "system:spec" } ])
      expect(reports).to be_empty
      expect(rule.status).to eq("paused")
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    it "still alerts when announcing the event fails (review L1, P7)" do
      run_id = start!
      events = []
      subscriber = ActiveSupport::Notifications.subscribe("plan_halted.standard_flags") { |*, payload| events << payload }
      allow(StandardFlags::Operations::Audit).to receive(:announce).and_raise(RuntimeError, "subscriber blew up")
      expect { op!(plan_ops::HaltPlan, run_id, cause: :harm) }.to output(/after-commit step of halt_plan failed/).to_stderr
      expect(events.size).to eq(1)
      expect(reports.map(&:first)).to contain_exactly(an_instance_of(described_class::Halted))
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    it "is logged as a warning" do
      run_id = start!
      log = StringIO.new
      StandardFlags.configure { |config| config.logger = Logger.new(log) }
      op!(plan_ops::HaltPlan, run_id, action: :hold)
      expect(log.string).to include("[standard_flags] plan :careful on flag:new_checkout halted (hold, manual): spec")
    end
  end
end
