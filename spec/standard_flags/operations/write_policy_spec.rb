require "spec_helper"

# config.validate_write: the value-aware write policy.
RSpec.describe StandardFlags::Operations::WritePolicy, ".check!", registry: OperationHelpers::REGISTRY do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }
  let(:ops) { OperationHelpers::Ops }
  let(:changes) { [] }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
  end

  def policy(&verdict)
    seen = changes
    StandardFlags.config.validate_write = lambda do |change|
      seen << change
      verdict ? verdict.call(change) : nil
    end
  end

  it "is off by default" do
    expect(StandardFlags.config.validate_write).to be_nil
    expect(op(ops::Ramp, :new_checkout, bps: 500)).to be_success
  end

  it "refuses a hook that can't be called" do
    expect { StandardFlags.config.validate_write = :nope }.to raise_error(ArgumentError, /call\(change\)/)
  end

  it "sees the proposed change: operation, target, actor, reason, and the state before and after" do
    policy
    op!(ops::Ramp, :new_checkout, bps: 500)
    change = changes.sole
    expect(change).to have_attributes(operation: "ramp", event: "standard_flags.flag.ramped", key: :new_checkout,
                                      cohort: nil, actor: system_actor, reason: "spec", status: "draft")
    expect(change.definition.key).to eq(:new_checkout)
    expect(change.before).to include(percentage_bps: nil, lock_version: 0)
    expect(change.after).to include(percentage_bps: 500, lock_version: 1)
    expect(change.details).to eq({})
  end

  it "allows only nil, true and an empty Array" do
    [ nil, true, [] ].each_with_index do |verdict, i|
      policy { verdict }
      expect(op(ops::Ramp, :new_checkout, bps: i + 1)).to be_success
    end
  end

  it "refuses any other answer, reporting each malformed kind once" do
    results = nil
    errors = collect_errors do
      results = [ :ok, { error: "x" }, 0, [ :no ], :ok ].map do |verdict|
        policy { verdict }
        op(ops::Ramp, :new_checkout, bps: 1)
      end
    end
    expect(results.map(&:code).uniq).to eq([ :refused ])
    expect(results.map { |r| r.errors.sole }).to eq([ "ramp on :new_checkout refused: config.validate_write returned a Symbol, which refuses",
                                                      "ramp on :new_checkout refused: config.validate_write returned a Hash, which refuses",
                                                      "ramp on :new_checkout refused: config.validate_write returned a Integer, which refuses",
                                                      "ramp on :new_checkout refused: config.validate_write returned a Array, which refuses",
                                                      "ramp on :new_checkout refused: config.validate_write returned a Symbol, which refuses" ])
    malformed = errors.reports.map { |r| r[:error].message }.grep(/\Aconfig.validate_write returned/)
    expect(malformed.size).to eq(4)
    expect(malformed.first).to start_with("config.validate_write returned a Symbol; return nil or true to allow")
  end

  describe "a refusal" do
    before do
      op!(ops::Ramp, :new_checkout, bps: 100)
      policy { |change| "100% needs a change ticket" if change.after[:percentage_bps] == 10_000 }
    end

    it "fails with :refused and the hook's message" do
      result = op(ops::Ramp, :new_checkout, bps: 10_000)
      expect(result).to have_attributes(success?: false, code: :refused,
                                        errors: [ "ramp on :new_checkout refused: 100% needs a change ticket" ])
      expect(op(ops::Ramp, :new_checkout, bps: 200)).to be_success
    end

    it "changes nothing: no rule change, no revision, no event" do
      revision = store.revision
      events = events_during { op(ops::Ramp, :new_checkout, bps: 10_000) }
      expect(events).to be_empty
      expect(store.rule(:new_checkout).percentage_bps).to eq(100)
      expect(store.revision).to eq(revision)
    end

    it "takes false (a generic message) and an Array of messages" do
      policy { false }
      expect(op(ops::Ramp, :new_checkout, bps: 1).errors).to eq([ "ramp on :new_checkout refused: refused by config.validate_write" ])
      policy { [ "one", "", "two" ] }
      expect(op(ops::Ramp, :new_checkout, bps: 1).errors).to eq([ "ramp on :new_checkout refused: one; two" ])
      policy { [ " " ] }
      expect(op(ops::Ramp, :new_checkout, bps: 1).errors).to eq([ "ramp on :new_checkout refused: refused by config.validate_write" ])
      policy { "" }
      expect(op(ops::Ramp, :new_checkout, bps: 1).code).to eq(:refused)
    end

    it "fails closed, and reports, when the hook raises" do
      policy { raise IOError, "policy service down" }
      result = nil
      errors = collect_errors { result = op(ops::SetValue, :ai_assistant, value: true) }
      expect(result).to have_attributes(code: :refused, errors: [ "set_value on :ai_assistant refused: config.validate_write raised IOError" ])
      # Rails.error merges its execution context in, so only ours is checked.
      expect(errors.reports.select { |r| r[:error].is_a?(IOError) }.map { |r| r[:context] })
        .to contain_exactly(include(operation: "set_value", flag: "ai_assistant"))
      expect(store.rule(:ai_assistant)).to be_nil
    end

    it "rolls back the rule created on first use" do
      policy { "no" }
      op(ops::SetValue, :strict_gates, value: :on)
      expect(store.rule(:strict_gates)).to be_nil
    end
  end

  describe "Change#values" do
    it "lists every value the rule names after the change, whatever its status" do
      policy
      op!(ops::CreateCohort, "staff", unit: :account)
      op!(ops::Stop, :strict_gates, serve: :off)
      op!(ops::SetVariants, :home_hero, weights: { control: 10_000 })
      op!(ops::Ramp, :strict_gates, bps: 100, value: :sensor)
      op!(ops::AttachCohort, :new_checkout, cohort: "staff", value: false)
      op!(ops::SetConditions, :new_checkout, segments: { "beta" => true })
      op!(ops::AddMembers, :new_checkout, keys: %w[acct-7731], value: true)
      by_operation = changes.to_h { |change| [ change.operation, change.values ] }
      expect(by_operation).to include("stop" => %w[off], "set_variants" => %w[control], "ramp" => %w[off sensor],
                                      "attach_cohort" => %w[off], "set_conditions" => %w[off on], "add_members" => %w[off on])
      expect(by_operation["create_cohort"]).to eq([])
    end

    it "includes the \"on\" an on/off flag's percentage serves without a rollout value" do
      policy { |change| "never on" if change.values.include?("on") }
      expect(op(ops::Ramp, :new_checkout, bps: 10_000)).to have_attributes(code: :refused)
      expect(op(ops::Ramp, :new_checkout, bps: 10_000, value: false)).to be_success
      expect(changes.map(&:values)).to eq([ %w[on], %w[off] ])
      expect(store.rule(:new_checkout).rollout_value).to eq("off")
    end

    it "lets a policy keep a flag off an unsafe value" do
      policy { |change| "strict_gates may not go on here" if change.key == :strict_gates && change.values.include?("on") }
      expect(op(ops::SetValue, :strict_gates, value: :sensor)).to be_success
      expect(op(ops::SetValue, :strict_gates, value: :on).code).to eq(:refused)
      expect(op(ops::Ramp, :strict_gates, bps: 100, value: :on).code).to eq(:refused)
      expect(op(ops::AddMembers, :strict_gates, keys: %w[acct-7731], value: :on).code).to eq(:refused)
      expect(store.rule(:strict_gates).fallthrough_value).to eq("sensor")
    end
  end

  it "passes details, never unit keys, for member and cohort operations" do
    policy
    op!(ops::CreateCohort, "staff", unit: :account)
    op!(ops::AddMembers, "cohort:staff", keys: OperationHelpers::SECRET_KEYS.first(2))
    op!(ops::AttachCohort, :new_checkout, cohort: "staff", value: true)
    op!(ops::AddMembers, :new_checkout, keys: OperationHelpers::SECRET_KEYS.first(1), value: true)
    created, cohort_members, attached, members = changes
    expect(created).to have_attributes(operation: "create_cohort", key: nil, cohort: "staff", definition: nil, status: nil)
    expect(created.after).to include(key: "staff", unit: "account")
    expect(cohort_members.details).to include(unit: "account", requested: 2, added: 2)
    expect(attached.details).to eq(cohort: "staff")
    expect(members.details).to include(unit: "account", value: "on", requested: 1)
    expect_no_unit_keys(changes)
  end

  it "applies to Restore's writes too" do
    trail = RestoreHelpers::RecordingTrail.new
    op!(ops::Ramp, :new_checkout, bps: 500)
    at = checkpoint
    op!(ops::Ramp, :new_checkout, bps: 900)
    policy { |change| "no restores today" if change.operation == "restore" }
    result = ops::Restore.call(at: at, reason: "bad ramp", keys: %w[new_checkout], apply: true, trail: trail)
    expect(result.code).to eq(:partial_failure)
    expect(result.value[:entries].sole).to include(status: "failed", error: "refused: restore on :new_checkout refused: no restores today")
    expect(store.rule(:new_checkout).percentage_bps).to eq(900)
  ensure
    trail&.stop
  end
end
