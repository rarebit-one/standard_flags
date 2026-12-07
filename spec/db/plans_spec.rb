require "spec_helper"

# Rollout plans against Postgres: standard_flags_plan_runs from the
# generated migration, the flag operations a plan drives in the same
# transaction, audit rows read back from audit_logs (written by a stand-in
# for standard_audit's Operation contract), and the tick's lease.
RSpec.describe "rollout plans on Postgres", :db, :plans, registry: PlanHelpers::REGISTRY do
  let(:models) { StandardFlags::Runtime::Models }
  let(:runs) { StandardFlags::Plans::PlanRunRecord }

  def self.audit_log
    @audit_log ||= Class.new(ActiveRecord::Base) { self.table_name = "audit_logs" }
  end

  def install_standard_audit(fail_on: nil)
    log = self.class.audit_log
    config = Struct.new(:enabled, :subscriptions, :raise_on_audit_write_error).new(true, [], true)
    operation = Module.new do
      def self.included(base)
        base.extend(Module.new { def audits(*) = nil })
      end

      private

      define_method(:audit!) do |action, actor: nil, metadata: {}, **|
        raise IOError, "audit store down" if fail_on && action.start_with?(fail_on)

        log.create!(event_type: action, actor_type: actor&.class&.name, metadata: metadata, occurred_at: Time.current)
      end
    end
    operation.const_set(:DeclarationError, Class.new(StandardError))
    audit = Module.new { define_singleton_method(:config) { config } }
    audit.const_set(:Operation, operation)
    stub_const("StandardAudit", audit)
  end

  before do
    require "standard_flags/runtime/active_record_store"
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.error_reporter = ->(*) { nil }
    install_standard_audit
    travel_to Time.utc(2026, 12, 1, 9)
  end

  after { StandardFlags::Operations::Audit.reset! }

  def plan_rows
    self.class.audit_log.where("event_type LIKE 'standard_flags.plan.%'").order(:occurred_at, :created_at)
  end

  def rule_bps
    models::Rule.where(key: "new_checkout").pick(:percentage_bps, :status)
  end

  def in_thread(&block)
    Thread.new { ActiveRecord::Base.connection_pool.with_connection(&block) }
  end

  it "uses the ActiveRecord plan store, whose table exists" do
    expect(StandardFlags::Plans.store).to be_a(StandardFlags::Plans::ActiveRecordStore).and(be_ready)
  end

  describe "a walk through advance, hold, halt and resume" do
    it "holds a thin stage, and never resumes it by itself" do
      walk_to(:still_held)
      expect(runs.find(walk_run_id)).to have_attributes(status: "halted", halt_action: "hold", halt_cause: "thin", lock_version: 1)
      expect(last_tick[:runs]).to be_empty
      expect(rule_bps).to eq([ 100, "running" ])
    end

    it "advances, then pauses the flag when a guard trips" do
      walk_to(:advanced)
      expect(rule_bps).to eq([ 1_000, "running" ])
      instance_exec(&walk_steps[:tripped])
      expect(rule_bps).to eq([ 1_000, "paused" ])
      expect(StandardFlags.evaluate(:new_checkout, for: for_account("acct-1")).rule_id).to be_nil
    end

    it "completes, with one audit row per transition in audit_logs" do
      walk_to(:completed)
      expect(runs.find(walk_run_id)).to have_attributes(status: "completed", stage_index: 3, lock_version: 8)
      expect(rule_bps).to eq([ 10_000, "running" ])
      expect(plan_rows.pluck(:event_type).map { |event| event.split(".").last })
        .to eq(%w[started halted resumed advanced halted resumed advanced advanced completed])
    end

    it "keeps the tick's evidence and the state before and after in each row" do
      walk_to(:held)
      halted = plan_rows.find_by(event_type: "standard_flags.plan.halted").metadata
      expect(halted).to include("actor_label" => "system:plan_tick", "plan" => "careful", "run_id" => walk_run_id,
                                "action" => "hold", "cause" => "thin",
                                "before" => include("status" => "running"), "after" => include("status" => "halted"))
      expect(halted["evidence"]).to eq("sample" => 10, "verdicts" => [ { "guard" => "error_rate", "status" => "pass",
                                                                       "counts" => { "trials" => 400, "events" => 4 },
                                                                       "detail" => "4/400 = 1.00% (ceiling 5.00%; not sequential)",
                                                                       "sequential" => false } ],
                                     "split_check" => "not applicable: :new_checkout doesn't log exposures")
    end
  end

  it "rolls the flag back with the plan when the plan's audit row can't be written" do
    install_standard_audit(fail_on: "standard_flags.plan.")
    result = op(plan_ops::StartPlan, :careful, target: :new_checkout)
    expect(result.code).to eq(:audit_failed)
    expect(models::Rule.where(key: "new_checkout")).not_to exist
    expect(runs.count).to eq(0)
    expect(self.class.audit_log.count).to eq(0)
  end

  it "answers :plan_active when the unique index catches a second active run, and leaves the transaction usable" do
    op!(plan_ops::StartPlan, :careful, target: :new_checkout)
    allow(StandardFlags::Plans::ActiveRecordStore::Transaction).to receive(:new).and_wrap_original do |original, *args|
      original.call(*args).tap { |tx| allow(tx).to receive(:active_run).and_return(nil) }
    end
    result = op(plan_ops::StartPlan, :quick, target: :new_checkout)
    expect(result.errors).to eq([ "flag:new_checkout already has a running plan" ])
    expect(runs.pluck(:plan)).to eq(%w[careful])
    expect(rule_bps).to eq([ 100, "running" ])
  end

  it "refuses an expected_revision the run has moved past" do
    run_id = op!(plan_ops::StartPlan, :careful, target: :new_checkout).value[:run][:id]
    op!(plan_ops::AdvancePlan, run_id, expected_revision: 0)
    expect(op(plan_ops::AdvancePlan, run_id, expected_revision: 0).code).to eq(:stale_revision)
  end

  describe "the tick's lease" do
    def lease
      ActiveRecord::Base.connection.select_one("SELECT holder, expires_at > now() AS held FROM standard_flags_plan_leases")
    end

    it "lets one tick run at a time, across connections, and gives the lease back" do
      op!(plan_ops::StartPlan, :careful, target: :new_checkout)
      entered = Queue.new
      release = Queue.new
      PlanHelpers::METRICS[:hook] = lambda do
        entered << true
        release.pop
      end
      first = in_thread { StandardFlags::Plans.tick! }
      entered.pop
      PlanHelpers::METRICS[:hook] = nil
      expect(in_thread { StandardFlags::Plans.tick! }.value).to eq(skipped: true, runs: [])
      expect(lease["held"]).to be(true)
      release << true
      expect(actions(first.value)).to eq([ :baking ])
      expect(lease["held"]).to be(false)
      expect(in_thread { StandardFlags::Plans.tick! }.value).to include(skipped: false)
    end

    it "holds no session state, so a pooler may hand each statement to another connection" do
      StandardFlags::Plans.tick!
      expect(ActiveRecord::Base.connection.select_value("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory'")).to eq(0)
    end

    it "is given back when the tick raises" do
      allow(StandardFlags::Plans::Tick).to receive(:new).and_raise(IOError, "boom")
      expect { StandardFlags::Plans.tick! }.to raise_error(IOError)
      expect(lease["held"]).to be(false)
    end

    it "expires, so a tick that died holding it blocks the next ones only until then" do
      ActiveRecord::Base.connection.execute("INSERT INTO standard_flags_plan_leases (name, holder, expires_at) " \
                                            "VALUES ('tick', 'dead', now() + interval '1 minute')")
      expect(StandardFlags::Plans.tick!).to include(skipped: true)
      ActiveRecord::Base.connection.execute("UPDATE standard_flags_plan_leases SET expires_at = now() - interval '1 second'")
      expect(StandardFlags::Plans.tick!).to include(skipped: false)
    end

    it "reports a tick that outlived its lease" do
      reports = []
      StandardFlags.config.error_reporter = ->(error, _context) { reports << error.message }
      allow(StandardFlags::Plans::Tick).to receive(:new).and_wrap_original do |original, **kwargs|
        ActiveRecord::Base.connection.execute("UPDATE standard_flags_plan_leases SET holder = 'someone else'")
        original.call(**kwargs)
      end
      StandardFlags::Plans.tick!
      expect(reports).to eq([ "a plan tick outlived its 900s lease; another tick may have run alongside it" ])
    end
  end

  it "keeps the tick's heartbeat without moving the run's revision" do
    run_id = op!(plan_ops::StartPlan, :careful, target: :new_checkout).value[:run][:id]
    tick!
    expect(runs.find(run_id)).to have_attributes(last_checked_at: Time.now.utc, last_error: nil, lock_version: 0,
                                                 stages: [ 100, 1_000, 5_000, 10_000 ], bake_seconds: 3_600.0, min_sample: 50)
    expect(StandardFlags::Plans.store.run(run_id)).to have_attributes(stages: [ 100, 1_000, 5_000, 10_000 ], min_sample: 50)
  end

  it "holds a plan whose flag a person paused, on Postgres" do
    run_id = op!(plan_ops::StartPlan, :careful, target: :new_checkout).value[:run][:id]
    op!(plan_ops::Pause, :new_checkout)
    expect(actions(tick!)).to eq([ :halted ])
    expect(runs.find(run_id)).to have_attributes(halt_cause: "drift", halt_action: "hold")
    expect(rule_bps).to eq([ 100, "paused" ])
  end

  it "cancels a run, leaving the flag as it is" do
    run_id = op!(plan_ops::StartPlan, :careful, target: :new_checkout).value[:run][:id]
    op!(plan_ops::CancelPlan, run_id)
    expect(runs.find(run_id)).to have_attributes(status: "cancelled")
    expect(rule_bps).to eq([ 100, "running" ])
    expect(op(plan_ops::StartPlan, :quick, target: :new_checkout)).to be_success
  end

  describe "a Pause from another connection between a plan's drift check and its write (Codex P1)" do
    # Armed after StartPlan, so the plan's next Ramp is the one raced.
    def pause_before_next_ramp
      paused = false
      allow(StandardFlags::Operations::Ramp).to receive(:call).and_wrap_original do |original, *args, **options|
        unless paused
          paused = true
          in_thread { StandardFlags::Operations::Pause.call(:new_checkout, actor: system_actor, reason: "emergency") }.value
            .then { |result| expect(result).to be_success }
        end
        original.call(*args, **options)
      end
    end

    it "refuses AdvancePlan, leaving the flag paused and the run on its stage" do
      run_id = op!(plan_ops::StartPlan, :quick, target: :new_checkout).value[:run][:id]
      pause_before_next_ramp
      result = op(plan_ops::AdvancePlan, run_id)
      expect(result.code).to eq(:target_drift)
      expect(rule_bps).to eq([ 500, "paused" ])
      expect(runs.find(run_id)).to have_attributes(status: "running", stage_bps: 500)
    end

    it "holds the plan from the tick" do
      run_id = op!(plan_ops::StartPlan, :quick, target: :new_checkout).value[:run][:id]
      pause_before_next_ramp
      travel 601
      expect(actions(tick!)).to eq([ :halted ])
      expect(runs.find(run_id)).to have_attributes(status: "halted", halt_action: "hold", halt_cause: "drift", stage_bps: 500)
      expect(rule_bps).to eq([ 500, "paused" ])
    end
  end

  it "keeps a stopped flag's exposures while a plan on it is halted, and purges them once it is cancelled" do
    run_id = op!(plan_ops::StartPlan, :quick, target: :new_checkout).value[:run][:id]
    op!(plan_ops::Stop, :new_checkout, serve: false)
    tick!
    rule_id = models::Rule.where(key: "new_checkout").pick(:id)
    models::Exposure.create!(rule_id: rule_id, epoch: 1, unit: "account", unit_key: "1", value: "on",
                             exposed_at: Time.now.utc - (2 * 86_400))
    StandardFlags.config.exposure_retention = 86_400
    expect(StandardFlags::Runtime.purge_exposures!).to eq({})
    op!(plan_ops::CancelPlan, run_id)
    expect(StandardFlags::Runtime.purge_exposures!).to eq(new_checkout: 1)
  end

  context "with a flag that logs exposures", registry: proc {
    instance_eval(&PlanHelpers::REGISTRY)
    flag :tracked_checkout, owner: "payments", remove_by: "2027-01-01", final: true, unit: :account, log_exposure: true
  } do
    it "refuses a fresh Restart while a halted plan targets it, reading the runs inside the rule's write" do
      run_id = op!(plan_ops::StartPlan, :quick, target: :tracked_checkout).value[:run][:id]
      op!(plan_ops::HaltPlan, run_id, cause: :harm)
      result = op(StandardFlags::Operations::Restart, :tracked_checkout, fresh: true)
      expect([ result.code, result.errors.first ]).to match([ :plan_active, include("plan :quick (run #{run_id}) is halted") ])
      expect(models::Rule.where(key: "tracked_checkout").pick(:status, :exposure_epoch)).to eq([ "paused", 1 ])
      op!(plan_ops::CancelPlan, run_id)
      expect(op!(StandardFlags::Operations::Restart, :tracked_checkout, fresh: true).value).to include(epoch: 2)
    end

    it "refuses Start while a halted plan targets the flag, and lets ResumePlan start it" do
      run_id = op!(plan_ops::StartPlan, :quick, target: :tracked_checkout).value[:run][:id]
      op!(plan_ops::HaltPlan, run_id, cause: :harm)
      expect(op(StandardFlags::Operations::Start, :tracked_checkout).code).to eq(:plan_active)
      expect(models::Rule.where(key: "tracked_checkout").pick(:status)).to eq("paused")
      op!(plan_ops::ResumePlan, run_id)
      expect(models::Rule.where(key: "tracked_checkout").pick(:status)).to eq("running")
      expect(runs.find(run_id).status).to eq("running")
    end

    it "starts the plan on the new epoch when a fresh Restart commits after StartPlan read the rule (review L2)" do
      run_id = op!(plan_ops::StartPlan, :quick, target: :tracked_checkout).value[:run][:id]
      op!(plan_ops::HaltPlan, run_id)
      op!(plan_ops::CancelPlan, run_id)
      restart = nil
      allow(StandardFlags::Operations::Start).to receive(:call).and_wrap_original do |original, *args, **options|
        # Another connection, which can't see StartPlan's uncommitted run, restarts the flag first.
        restart ||= in_thread { StandardFlags::Operations::Restart.call(:tracked_checkout, actor: system_actor, reason: "x", fresh: true) }.value
        original.call(*args, **options)
      end
      result = op(plan_ops::StartPlan, :quick, target: :tracked_checkout)
      expect(restart.value).to include(fresh: true, epoch: 2)
      expect(result).to be_success
      expect(runs.find(result.value[:run][:id])).to have_attributes(status: "running", stage_bps: 500)
      expect(models::Rule.where(key: "tracked_checkout").pick(:status, :percentage_bps, :exposure_epoch)).to eq([ "running", 500, 2 ])
    end
  end

  it "fails a write the database refuses with :store_error, naming only the error class" do
    allow(StandardFlags::Plans::PlanRunRecord).to receive(:create!).and_raise(ActiveRecord::StatementInvalid, "secret detail")
    result = op(plan_ops::StartPlan, :careful, target: :new_checkout)
    expect([ result.code, result.errors ]).to eq([ :store_error, [ "plan write failed: ActiveRecord::StatementInvalid" ] ])
    expect(models::Rule.where(key: "new_checkout")).not_to exist
  end

  it "wraps read failures as StoreError" do
    store = StandardFlags::Plans.store
    allow(StandardFlags::Plans::PlanRunRecord).to receive(:where).and_raise(ActiveRecord::StatementInvalid, "nope")
    expect { store.run("1") }.to raise_error(StandardFlags::Runtime::StoreError, "plan run read failed: ActiveRecord::StatementInvalid")
  end
end
