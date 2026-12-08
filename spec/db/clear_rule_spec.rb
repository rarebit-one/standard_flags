require "spec_helper"

# ClearRule on Postgres: the rule row deleted under its lock, with the
# foreign keys from memberships and exposures as a backstop; removed
# memberships deleted only when asked; a claim racing the clear; and the
# audit row read back through AuditTrail, where the clear ends the rule.
RSpec.describe "ClearRule on Postgres", :db, registry: proc {
  instance_eval(&OperationHelpers::REGISTRY)
  flag :logged_checkout, owner: "payments", remove_by: "2027-01-01", final: true, unit: :account, log_exposure: true
} do
  let(:models) { StandardFlags::Runtime::Models }
  let(:ops) { OperationHelpers::Ops }
  let(:store) { StandardFlags::Runtime.store }

  def self.audit_log
    @audit_log ||= Class.new(ActiveRecord::Base) do
      self.table_name = "audit_logs"
      scope :reverse_chronological, -> { order(occurred_at: :desc, created_at: :desc) }
    end
  end

  def install_standard_audit
    log = self.class.audit_log
    config = Struct.new(:enabled, :subscriptions, :raise_on_audit_write_error).new(true, [], true)
    operation = Module.new do
      def self.included(base)
        base.extend(Module.new { def audits(*) = nil })
      end

      private

      define_method(:audit!) do |action, actor: nil, metadata: {}, **|
        log.create!(event_type: action, actor_type: actor&.class&.name, metadata: metadata, occurred_at: Time.current)
      end
    end
    operation.const_set(:DeclarationError, Class.new(StandardError))
    audit = Module.new { define_singleton_method(:config) { config } }
    audit.const_set(:Operation, operation)
    audit.const_set(:AuditLog, log)
    stub_const("StandardAudit", audit)
  end

  before do
    require "standard_flags/runtime/active_record_store"
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.track_evaluations = false
    StandardFlags.config.error_reporter = ->(*) { nil }
    install_standard_audit
  end

  after { StandardFlags::Operations::Audit.reset! }

  def clear(key, **args)
    op(ops::ClearRule, key, **args)
  end

  def rule_id(key)
    models::Rule.where(key: key.to_s).pick(:id)
  end

  it "deletes the row, bumps the revision and writes an audit row with the whole rule before and nothing after" do
    op!(ops::SetValue, :global_banner, value: true)
    op!(ops::SetConditions, :global_banner, platforms: %w[ios])
    revision = models::State.pick(:revision)

    result = clear(:global_banner, expected_revision: 2)
    expect(result).to be_success, -> { result.inspect }
    expect([ models::Rule.where(key: "global_banner").exists?, models::State.pick(:revision) ]).to eq([ false, revision + 1 ])
    row = self.class.audit_log.find_by!(event_type: "standard_flags.flag.cleared")
    expect(row.metadata).to include("key" => "global_banner", "after" => nil, "cleared_revision" => 2, "removed_members" => 0,
                                    "store_revision" => revision + 1)
    expect(row.metadata["before"]).to include("status" => "running", "fallthrough_value" => "on", "weight_history" => [],
                                              "conditions" => { "platforms" => [ "ios" ] }, "lock_version" => 2)
    expect(StandardFlags.evaluate(:global_banner)).to have_attributes(value: false, reason: "DEFAULT")
  end

  it "refuses live members; deletes removed ones only with purge_membership_history: true" do
    op!(ops::AddMembers, :new_checkout, keys: %w[acct-7731 acct-7732])
    expect(clear(:new_checkout).errors.first).to include("has 2 member(s)")
    op!(ops::RemoveMembers, :new_checkout, keys: %w[acct-7731 acct-7732])
    id = rule_id(:new_checkout)
    expect([ clear(:new_checkout).errors.first, models::Membership.where(rule_id: id).count ])
      .to match([ include("keeps 2 removed membership(s)"), 2 ])

    expect(clear(:new_checkout, purge_membership_history: true).value).to include(removed_members: 2)
    expect([ models::Membership.where(rule_id: id).count, models::Rule.exists?(id) ]).to eq([ 0, false ])
    metadata = self.class.audit_log.find_by!(event_type: "standard_flags.flag.cleared").metadata
    expect(metadata).to include("removed_members" => 2).and(satisfy { |m| !m.to_json.include?("acct-7731") })
  end

  it "refuses a rule with exposures in any epoch" do
    op!(ops::Ramp, :logged_checkout, bps: 10_000)
    op!(ops::Start, :logged_checkout)
    store.claim_exposures(rule_id: rule_id(:logged_checkout), epoch: 1, unit: :account, entries: [ [ "7", "on" ] ], replace: false)
    expect(clear(:logged_checkout).errors.first).to include("(1 in epoch 1)")
    expect(models::Rule.where(key: "logged_checkout").exists?).to be(true)
  end

  it "keeps the foreign keys as a backstop: a delete with an exposure still referencing the row fails and rolls back" do
    op!(ops::Ramp, :logged_checkout, bps: 10_000)
    id = rule_id(:logged_checkout)
    store.claim_exposures(rule_id: id, epoch: 1, unit: :account, entries: [ [ "7", "on" ] ], replace: false)
    allow(StandardFlags::Runtime.store).to receive(:exposures_by_epoch).and_return({})
    expect(clear(:logged_checkout).code).to eq(:store_error)
    expect(models::Rule.exists?(id)).to be(true)
  end

  # Store errors carry only the error class: a driver message can name
  # tables, columns, bound values or connection details.
  describe "a failing query" do
    let(:secret) { "PG::ConnectionBad: connection to server at 10.0.0.9 failed: password authentication failed for user" }

    before do
      op!(ops::Ramp, :logged_checkout, bps: 10_000)
      op!(ops::Start, :logged_checkout)
    end

    it "reaches the Result, the report and the MCP tool as the error class only" do
      allow(models::Exposure).to receive(:where).and_raise(ActiveRecord::StatementInvalid, secret)
      reports = []
      StandardFlags.config.error_reporter = ->(error, *, **) { reports << error.message }
      result = clear(:logged_checkout, dry_run: true)
      expect([ result.code, result.errors ]).to eq([ :store_error, [ "exposure count failed: ActiveRecord::StatementInvalid" ] ])
      tool = StandardFlags::MCP.tool("clear_rule").call({ "key" => "logged_checkout", "reason" => "x", "expected_revision" => 2 },
                                                        actor: system_actor)
      expect(tool["error"]).to eq("code" => "store_error", "message" => "exposure count failed: ActiveRecord::StatementInvalid")
      expect(reports.join).not_to include("10.0.0.9")
    end

    it "keeps count_exposures, which the readouts call, to the class too" do
      allow(models::Exposure).to receive(:where).and_raise(ActiveRecord::StatementInvalid, secret)
      expect { store.count_exposures(rule_id(:logged_checkout), epoch: 1) }
        .to raise_error(StandardFlags::Runtime::StoreError, "exposure count failed: ActiveRecord::StatementInvalid")
    end

    it "gives a write the database refuses (the foreign key backstop) as the class only" do
      store.claim_exposures(rule_id: rule_id(:logged_checkout), epoch: 1, unit: :account, entries: [ [ "7", "on" ] ], replace: false)
      allow(StandardFlags::Runtime.store).to receive(:exposures_by_epoch).and_return({})
      expect(clear(:logged_checkout).errors).to eq([ "write failed: ActiveRecord::InvalidForeignKey" ])
    end
  end

  describe "racing a claim" do
    before do
      op!(ops::Ramp, :logged_checkout, bps: 10_000)
      op!(ops::Start, :logged_checkout)
    end

    # A host transaction that claims (which locks the rule row) and holds
    # it open until `release` is pushed to.
    def hold_claim(id, release)
      claimed = Queue.new
      thread = Thread.new do
        models::Record.connection_pool.with_connection do
          models::Record.transaction do
            store.claim_exposures(rule_id: id, epoch: 1, unit: :account, entries: [ [ "7", "on" ] ], replace: false)
            claimed << true
            release.pop
          end
        end
      end
      claimed.pop
      thread
    end

    # The clear waits on the row, then sees the claim once it commits.
    it "waits for a claim holding the rule row, then refuses on its exposure" do
      id = rule_id(:logged_checkout)
      release = Queue.new
      claimer = hold_claim(id, release)
      clearing = Thread.new { models::Record.connection_pool.with_connection { clear(:logged_checkout) } }
      expect(clearing.join(0.3)).to be_nil # still waiting on the row lock
      release << true
      claimer.join
      result = clearing.value
      expect([ result.code, models::Rule.exists?(id) ]).to eq([ :invalid, true ])
      expect(result.errors.first).to include("(1 in epoch 1)")
    end

    it "leaves nothing for a claim that lands after the clear: the claim fails on the foreign key, inserting nothing" do
      id = rule_id(:logged_checkout)
      expect(clear(:logged_checkout)).to be_success
      expect do
        store.claim_exposures(rule_id: id, epoch: 1, unit: :account, entries: [ [ "7", "on" ] ], replace: false)
      end.to raise_error(StandardFlags::Runtime::StoreError)
      expect(models::Exposure.count).to eq(0)
    end
  end

  it "reads back the clears that deleted removed memberships, for Restore's note" do
    op!(ops::AddMembers, :new_checkout, keys: %w[acct-7731])
    with_members = checkpoint
    op!(ops::RemoveMembers, :new_checkout, keys: %w[acct-7731])
    op!(ops::ClearRule, :new_checkout, purge_membership_history: true)
    purged = StandardFlags::AuditTrail.new.purged_by_clears(with_members)
    expect(purged.transform_values { |clears| clears.map(&:last) }).to eq(new_checkout: [ 1 ])
  end

  it "starts a rule created again above the store revision, so no revision read before the clear matches it" do
    op!(ops::SetValue, :global_banner, value: true)
    op!(ops::SetConditions, :global_banner, platforms: %w[ios])
    clear(:global_banner, expected_revision: 2)
    store_revision = models::State.pick(:revision)
    expect(op!(ops::SetValue, :global_banner, value: false, expected_revision: 0).value[:revision]).to eq(store_revision + 1)
    expect([ 0, 1, 2 ].map { |stale| op(ops::SetValue, :global_banner, value: true, expected_revision: stale).code })
      .to eq(%i[stale_revision stale_revision stale_revision])
    expect(models::Rule.find_by!(key: "global_banner")).to have_attributes(fallthrough_value: "off", lock_version: store_revision + 1)
  end

  # A SetValue on a thread whose create_rule pauses before its insert
  # (after its lock_rule found no rule) until `resume` is pushed to.
  def create_paused_before_insert(key, resume)
    paused = Queue.new
    allow(models::Rule).to receive(:insert_all).and_wrap_original do |original, *args, **kwargs|
      if Thread.current[:pause_create]
        Thread.current[:pause_create] = false
        paused << true
        resume.pop
      end
      original.call(*args, **kwargs)
    end
    thread = Thread.new do
      models::Record.connection_pool.with_connection do
        Thread.current[:pause_create] = true
        op(ops::SetValue, key, value: true)
      end
    end
    paused.pop
    thread
  end

  # Meanwhile another writer creates the rule and a clear deletes it, both
  # committing. The paused create's seed is read after its insert, so it
  # sees the clear's revision and never takes the cleared rule's.
  it "seeds a rule created while a create and a clear of the same key commit from the revision after the clear" do
    resume = Queue.new
    creating = create_paused_before_insert(:global_banner, resume)
    cleared = op!(ops::SetValue, :global_banner, value: false).value[:revision]
    expect(clear(:global_banner, expected_revision: cleared)).to be_success
    resume << true

    created = creating.value
    expect(created).to be_success, -> { created.inspect }
    expect(created.value[:revision]).to be > cleared
    expect(op(ops::SetValue, :global_banner, value: false, expected_revision: cleared).code).to eq(:stale_revision)
  end

  it "ends the rule in AuditTrail: a restore after the clear clears the rule created since, before it creates it again" do
    op!(ops::SetValue, :global_banner, value: true)
    op!(ops::SetConditions, :global_banner, platforms: %w[ios])
    before_clear = checkpoint
    op!(ops::ClearRule, :global_banner)
    after_clear = checkpoint
    revision = op!(ops::SetValue, :global_banner, value: false).value[:revision]

    trail = StandardFlags::AuditTrail.new
    expect([ trail.rule_states(Time.now)[:global_banner].values_at("fallthrough_value", "lock_version"),
             trail.rule_states(after_clear)[:global_banner] ]).to eq([ [ "off", revision ], StandardFlags::AuditTrail::CLEARED ])

    restore = ->(at) { StandardFlags::Operations::Restore.call(at: at, keys: %w[global_banner], apply: true, reason: "spec") }
    expect(restore.call(after_clear)).to be_success
    expect(models::Rule.where(key: "global_banner").exists?).to be(false)
    expect(restore.call(before_clear)).to be_success
    expect(models::Rule.find_by!(key: "global_banner")).to have_attributes(status: "running", fallthrough_value: "on",
                                                                          conditions: { "platforms" => [ "ios" ] })
  end
end
