require "spec_helper"

# ClearRule deletes a flag's stored rule, so the flag serves from code
# again. It refuses while a plan, the exposure ledger or memberships still
# depend on the rule, and its audit row keeps the whole rule.
RSpec.describe StandardFlags::Operations::ClearRule, ".call", :plans, registry: proc {
  instance_eval(&PlanHelpers::REGISTRY)
  flag :tracked_checkout, owner: "payments", remove_by: "2027-01-01", final: true, unit: :account, log_exposure: true
  flag :coded_banner, owner: "web", remove_by: "2027-01-01", final: true
  static_rule :coded_banner, fallthrough_value: true
} do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }
  let(:ops) { OperationHelpers::Ops }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    StandardFlags.config.error_reporter = ->(*) { nil }
    travel_to Time.utc(2026, 12, 1, 9)
  end

  def clear(key, **args)
    op(described_class, key, **args)
  end

  def evaluate(key, id = "acct-1")
    StandardFlags.evaluate(key, for: for_account(id))
  end

  describe "a rule nothing depends on" do
    before do
      op!(ops::SetValue, :global_banner, value: true)
      op!(ops::SetConditions, :global_banner, platforms: %w[ios])
    end

    it "deletes it, so the flag serves its code default, and bumps the revision once" do
      expect(evaluate(:global_banner)).to have_attributes(value: true, reason: "TARGETING_MATCH")
      revision = store.revision
      result = clear(:global_banner, expected_revision: 2)

      expect(result).to be_success, -> { result.inspect }
      expect([ store.rule(:global_banner), store.revision ]).to eq([ nil, revision + 1 ])
      expect(result.value).to include(key: :global_banner, rule: nil, revision: nil, store_revision: revision + 1,
                                      cleared_revision: 2, removed_members: 0,
                                      cleared: include(status: "running", fallthrough_value: "on", lock_version: 2))
      expect(evaluate(:global_banner)).to have_attributes(value: false, reason: "DEFAULT", rule_id: nil)
    end

    it "audits the whole rule before (settings and weight history) and nothing after" do
      before_state = store.rule(:global_banner).audit_state.merge(weight_history: [])
      events = events_during { clear(:global_banner) }
      expect(events.map(&:first)).to eq([ "standard_flags.flag.cleared", "change.standard_flags" ])
      expect(events.first.last).to include(key: "global_banner", before: before_state, after: nil, revision: nil,
                                           cleared_revision: 2, removed_members: 0, actor_label: "system:spec",
                                           reason: "spec")
    end

    it "lets the next write create a new rule from scratch, its revisions above every one the cleared rule had" do
      clear(:global_banner, expected_revision: 2)
      store_revision = store.revision
      result = op!(ops::SetValue, :global_banner, value: true)
      expect(store.rule(:global_banner)).to have_attributes(status: "running", conditions: {}, lock_version: store_revision + 1)
      expect(result.value[:revision]).to eq(store_revision + 1)
      expect(store_revision + 1).to be > 2
    end

    it "never lets a revision read before the clear match the rule created after it" do
      clear(:global_banner, expected_revision: 2)
      op!(ops::SetValue, :global_banner, value: false)
      [ 0, 1, 2 ].each do |stale|
        result = op(ops::SetValue, :global_banner, value: true, expected_revision: stale)
        expect(result.code).to eq(:stale_revision), "expected_revision #{stale}"
      end
      expect(store.rule(:global_banner).fallthrough_value).to eq("off")
    end

    it "checks a rule a concurrent writer created (created_rule? false) against its revision, not as no stored rule" do
      clear(:global_banner, expected_revision: 2)
      op!(ops::SetValue, :global_banner, value: false)
      # As if the rule appeared between this write's lock_rule and create_rule.
      allow(store).to receive(:write).and_wrap_original do |write, &block|
        write.call { |tx| block.call(tx.tap { allow(tx).to receive(:lock_rule).and_return(nil) }) }
      end
      result = op(ops::SetValue, :global_banner, value: true, expected_revision: 0)
      expect(result.code).to eq(:stale_revision)
      expect(result.errors.join).to include("is at revision #{store.rule(:global_banner).lock_version}")
    end

    it "takes expected_revision: 0 as \"no stored rule\", so it creates the rule again after a clear" do
      clear(:global_banner, expected_revision: 2)
      expect(op(ops::SetValue, :global_banner, value: true, expected_revision: 2).code).to eq(:stale_revision)
      expect(store.rule(:global_banner)).to be_nil
      expect(op(ops::SetValue, :global_banner, value: true, expected_revision: 0)).to be_success
    end

    it "refuses a stale expected_revision, keeping the rule" do
      result = clear(:global_banner, expected_revision: 1)
      expect(result.code).to eq(:stale_revision)
      expect(store.rule(:global_banner)).not_to be_nil
    end

    it "with dry_run: true checks and shows the rule, changing nothing and publishing nothing" do
      revision = store.revision
      result = nil
      events = events_during { result = clear(:global_banner, dry_run: true) }
      expect(result).to be_success
      expect(result.value).to include(key: :global_banner, dry_run: true, revision: 2, removed_members: 0)
      expect(result.value.values_at(:cleared, :rule)).to all(include(status: "running", weight_history: []))
      expect([ store.revision, store.rule(:global_banner).lock_version, events ]).to eq([ revision, 2, [] ])
    end

    it "is refused by config.validate_write, keeping the rule and writing no row" do
      seen = []
      StandardFlags.config.validate_write = lambda { |change|
        seen << [ change.operation, change.event, change.after ]
        "rules are not cleared on Fridays"
      }
      events = []
      result = nil
      events = events_during { result = clear(:global_banner) }
      expect(result.code).to eq(:refused)
      expect(seen).to eq([ [ "clear_rule", "standard_flags.flag.cleared", nil ] ])
      expect([ store.rule(:global_banner).nil?, events ]).to eq([ false, [] ])
    end

    it "takes only true or false for its switches" do
      expect(clear(:global_banner, dry_run: "yes")).to have_attributes(code: :invalid, errors: [ "dry_run must be true or false" ])
      expect(clear(:global_banner, purge_membership_history: 1).code).to eq(:invalid)
      expect(store.rule(:global_banner)).not_to be_nil
    end
  end

  describe "refusals" do
    it "a flag with no stored rule" do
      result = clear(:global_banner)
      expect(result).to have_attributes(code: :invalid, errors: [ ":global_banner has no stored rule; it already serves from code" ])
      expect(store.rule(:global_banner)).to be_nil
    end

    it "an undeclared or tombstoned key with no stored rule (only the missing rule is refused)" do
      expect(clear(:nope)).to have_attributes(code: :invalid, errors: [ ":nope has no stored rule; it already serves from code" ])
      expect(clear(:old_banner).code).to eq(:invalid)
    end

    it "fails when the store can't say whether it keeps exposures" do
      op!(ops::SetValue, :global_banner, value: true)
      allow(store).to receive(:exposures?).and_raise(StandardFlags::Runtime::StoreError, "exposure table check failed")
      expect(clear(:global_banner).code).to eq(:store_error)
      expect(store.rule(:global_banner)).not_to be_nil
    end

    it "an ENV-pinned flag" do
      op!(ops::SetValue, :global_banner, value: true)
      StandardFlags.config.env_source = { "STANDARD_FLAGS_GLOBAL_BANNER" => "true" }
      expect(clear(:global_banner).code).to eq(:pinned_by_env)
    end

    it "a flag a running plan targets, naming the plan" do
      run_id = op!(plan_ops::StartPlan, :quick, target: :new_checkout).value[:run][:id]
      result = clear(:new_checkout)
      expect(result.code).to eq(:plan_active)
      expect(result.errors.first).to include("plan :quick (run #{run_id}) is running on flag:new_checkout", "CancelPlan")
      expect(store.rule(:new_checkout)).not_to be_nil
    end

    it "a flag a halted plan targets, and not once the plan is cancelled" do
      run_id = op!(plan_ops::StartPlan, :quick, target: :new_checkout).value[:run][:id]
      op!(plan_ops::HaltPlan, run_id)
      expect(clear(:new_checkout).errors.first).to include("is halted")
      op!(plan_ops::CancelPlan, run_id)
      expect(clear(:new_checkout)).to be_success
    end

    it "a plan the registry it is given declares, even when the global one declares none" do
      planned = StandardFlags.registry
      op!(plan_ops::StartPlan, :quick, target: :new_checkout)
      StandardFlags.define(&OperationHelpers::REGISTRY)
      expect(StandardFlags.registry.plans).to be_empty
      expect(op(described_class, :new_checkout, registry: planned).code).to eq(:plan_active)
    end

    it "never reached by Restore, which skips a plan's target before planning a clear" do
      trail = RestoreHelpers::RecordingTrail.new
      op!(ops::Ramp, :new_checkout, bps: 100)
      op!(described_class, :new_checkout)
      travel(60)
      at = Time.now
      travel(60)
      op!(plan_ops::StartPlan, :quick, target: :new_checkout)
      result = StandardFlags::Operations::Restore.call(at: at, keys: %w[new_checkout], apply: true, reason: "spec", trail: trail)
      expect(result.value[:entries]).to match([ include(target: "new_checkout", status: "skipped", changes: [],
                                                        notes: [ include("plan :quick", "skipped (cancel the plan first)") ]) ])
      expect(store.rule(:new_checkout)).not_to be_nil
    ensure
      trail&.stop
    end

    it "fails closed when the plan runs can't be read" do
      op!(ops::SetValue, :global_banner, value: true)
      allow(StandardFlags::Plans).to receive(:active_flag_run).and_raise(StandardFlags::Runtime::StoreError, "plan runs read failed")
      expect(clear(:global_banner).code).to eq(:store_error)
      expect(store.rule(:global_banner)).not_to be_nil
    end

    describe "exposures" do
      before do
        op!(ops::Ramp, :tracked_checkout, bps: 10_000)
        op!(ops::Start, :tracked_checkout)
      end

      it "in the current epoch: an experiment's readout, so it points to Stop" do
        store.put_exposure(:tracked_checkout, unit: :account, unit_key: "acct-7731", value: true)
        result = clear(:tracked_checkout)
        expect(result.code).to eq(:invalid)
        expect(result.errors.first).to include("has exposures in the ledger (1 in epoch 1)", "readout", "Stop it instead",
                                               "flags:exposures:purge")
        expect(result.errors.first).not_to include("acct-7731")
        expect(store.rule(:tracked_checkout)).not_to be_nil
      end

      it "in a past epoch only" do
        store.put_exposure(:tracked_checkout, unit: :account, unit_key: "acct-7731", value: true)
        op!(ops::Pause, :tracked_checkout)
        op!(ops::Restart, :tracked_checkout, fresh: true)
        result = clear(:tracked_checkout)
        expect(result.errors.first).to include("(1 in epoch 1)")
        expect(result.errors.first).not_to include("readout")
      end

      it "goes through once a purge has deleted them all" do
        store.put_exposure(:tracked_checkout, unit: :account, unit_key: "acct-7731", value: true, exposed_at: Time.now - 86_400)
        op!(ops::Stop, :tracked_checkout, serve: true)
        StandardFlags.config.exposure_retention = 3_600
        expect(StandardFlags::Runtime.purge_exposures!).to eq(tracked_checkout: 1)
        expect(clear(:tracked_checkout)).to be_success
        expect(store.rule(:tracked_checkout)).to be_nil
      end
    end

    describe "memberships" do
      before { op!(ops::AddMembers, :new_checkout, keys: %w[acct-7731 acct-7732]) }

      it "live members (expired ones count): remove them first" do
        result = clear(:new_checkout)
        expect(result).to have_attributes(code: :invalid)
        expect(result.errors.first).to include("has 2 member(s), expired ones included", "RemoveMembers")
        expect(result.errors.first).not_to include("acct-7731")
      end

      it "removed members (Restore's history), unless purge_membership_history: true deletes them" do
        op!(ops::RemoveMembers, :new_checkout, keys: %w[acct-7731 acct-7732])
        refused = clear(:new_checkout)
        expect(refused.errors.first).to include("keeps 2 removed membership(s)", "membership_retention",
                                                "purge_membership_history: true")
        dry = clear(:new_checkout, purge_membership_history: true, dry_run: true)
        expect([ refused.code, dry.value[:removed_members], store.removed_memberships.size ]).to eq([ :invalid, 2, 2 ])

        result = nil
        events = events_during { result = clear(:new_checkout, purge_membership_history: true) }
        expect([ result.value[:removed_members], events.first.last[:removed_members] ]).to eq([ 2, 2 ])
        expect_no_unit_keys(result, result.value, events)
        expect([ store.rule(:new_checkout), store.removed_memberships ]).to eq([ nil, [] ])
      end

      it "purge_membership_history never deletes live members" do
        expect(clear(:new_checkout, purge_membership_history: true).code).to eq(:invalid)
        expect(store.rule(:new_checkout).member_count).to eq(2)
      end
    end
  end

  it "clears a stored rule a static rule shadows (precedence :over), which serves before and after" do
    store.put_rule(:coded_banner, status: :stopped, stop_value: "off")
    served = -> { evaluate(:coded_banner).then { |e| [ e.value, e.reason ] } }
    expect(served.call).to eq([ true, "TARGETING_MATCH" ])
    expect(clear(:coded_banner)).to be_success
    expect(store.rule(:coded_banner)).to be_nil
    expect(served.call).to eq([ true, "TARGETING_MATCH" ])
  end

  # `flags:stale` reports these orphans; no other operation may touch them.
  describe "a leftover rule of a key the registry tombstones or no longer declares" do
    before do
      store.put_rule(:old_banner, status: :running, fallthrough_value: "on")
      store.put_rule(:retired_banner, status: :stopped, stop_value: "off")
    end

    it "is cleared, audited, with the key still authorised" do
      calls = []
      StandardFlags.config.authorize = ->(actor, scope, key) { calls << [ actor.to_s, scope, key ] }
      events = events_during do
        expect(clear(:old_banner)).to be_success
        expect(clear(:retired_banner)).to be_success
      end
      expect([ store.rule(:old_banner), store.rule(:retired_banner) ]).to eq([ nil, nil ])
      expect(calls).to eq([ [ "system:spec", "flags:write", :old_banner ], [ "system:spec", "flags:write", :retired_banner ] ])
      expect(events.map(&:first).uniq).to eq([ "standard_flags.flag.cleared", "change.standard_flags" ])
    end

    it "is still refused to every other operation" do
      expect(op(ops::Pause, :old_banner).code).to eq(:tombstoned_flag)
      expect(op(ops::Stop, :retired_banner, serve: false).code).to eq(:unknown_flag)
    end

    it "keeps the other guards: a stale revision, and members" do
      expect(clear(:old_banner, expected_revision: 9).code).to eq(:stale_revision)
      store.add_member(rule: :retired_banner, unit: :account, unit_key: "acct-7731", value: "on")
      expect(clear(:retired_banner).errors.first).to include("member(s)")
    end
  end

  it "is refused by a store whose transactions can't delete rules" do
    # A store written before ClearRule: its transaction has no delete_rule.
    older = Class.new(SimpleDelegator) do
      def respond_to_missing?(name, include_private = false) = name != :delete_rule && super
    end
    store.define_singleton_method(:write) { |&block| super() { |tx| block.call(older.new(tx)) } }
    op!(ops::SetValue, :global_banner, value: true)
    result = clear(:global_banner)
    expect(result.code).to eq(:invalid)
    expect(result.errors.first).to include("can't delete rules")
  end
end
