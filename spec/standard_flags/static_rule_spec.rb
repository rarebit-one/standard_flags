require "spec_helper"

RSpec.describe StandardFlags::StaticRule do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }
  let(:ops) { StandardFlags::Operations }
  let(:system) { StandardFlags::Actor.system("spec") }

  def declare(&rules)
    define_flags do
      unit :account, from: ->(ctx) { ctx.account }
      flag :new_checkout, owner: "payments", remove_by: "2027-01-01", final: true, unit: :account
      mode :strict_gates, owner: "platform", preset: :sensor, unit: :account
      kill_switch :ai_assistant, owner: "assistant"
      flag :global_banner, owner: "web", remove_by: "2027-01-01", final: true
      instance_eval(&rules) if rules
    end
  end

  def runtime_on
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
  end

  def value(key, account: "acct-1")
    StandardFlags.evaluate(key, for: for_account(account))
  end

  describe "declaring" do
    def expect_refused(message, &rules)
      expect { declare(&rules) }.to raise_error(StandardFlags::DefinitionError, message)
    end

    it "checks the rule as Start would, naming the flag" do
      expect_refused("static_rule :nope names no declared flag") { static_rule :nope, status: :running }
      expect_refused(/static_rule :new_checkout has unknown attribute\(s\): :cohorts/) { static_rule :new_checkout, cohorts: { staff: true } }
      expect_refused(/static_rule :new_checkout status: must be one of running\/stopped/) { static_rule :new_checkout, status: :paused }
      expect_refused(/precedence: must be one of \[:over, :under\]/) { static_rule :new_checkout, precedence: :sideways }
      expect_refused(/fallthrough_value :maybe is not one of off\/sensor\/on/) { static_rule :strict_gates, fallthrough_value: :maybe }
      expect_refused(/bps must be an Integer from 0 to 10000/) { static_rule :new_checkout, percentage_bps: 20_000 }
      expect_refused(/:global_banner has no unit: declared, so it cannot have targeting/) { static_rule :global_banner, percentage_bps: 500 }
      expect_refused(/:strict_gates has a percentage but no rollout value/) { static_rule :strict_gates, percentage_bps: 500 }
      expect_refused(/version range "nope" does not parse/) { static_rule :new_checkout, platforms: %w[ios], versions: { ios: "nope" } }
      expect_refused("static_rule :new_checkout is declared twice") do
        static_rule :new_checkout
        static_rule :new_checkout
      end
    end

    it "stores values in stored form, conditions translated, the flag key as salt, and running by default" do
      declare do
        static_rule :strict_gates, percentage_bps: 2_500, rollout_value: :on, fallthrough_value: :sensor,
                                   platforms: %w[iOS], versions: { ios: "~> 2.0" }, segments: { "beta" => :off }
      end
      rule = StandardFlags.registry.static_rule(:strict_gates).rule
      expect(rule).to have_attributes(status: "running", salt: "strict_gates", hash_version: 2, percentage_bps: 2_500,
                                      rollout_value: "on", fallthrough_value: "sensor", member_count: 0)
      expect(rule.conditions).to eq("platforms" => [ "ios" ], "versions" => { "ios" => ">=2.0.0 <3.0.0-0" },
                                    "segments" => [ { "name" => "beta", "value" => "off" } ])
      expect(StandardFlags.registry.static_rule(:strict_gates).precedence).to eq(:over)
    end

    it "takes the flag's bucketing: salt and version" do
      define_flags do
        unit :account, from: ->(ctx) { ctx.account }
        flag :migrated, owner: "x", remove_by: "2027-01-01", final: true, unit: :account, bucketing: { version: 1, salt: "old" }
        static_rule :migrated, percentage_bps: 100
      end
      expect(StandardFlags.registry.static_rule(:migrated).rule).to have_attributes(salt: "old", hash_version: 1)
    end

    it "survives Registry#with_unit_key" do
      declare { static_rule :new_checkout, fallthrough_value: true }
      expect(StandardFlags.registry.with_unit_key(:account, "acct-1").static_rule(:new_checkout)).not_to be_nil
    end
  end

  describe "serving" do
    it "serves with runtime rules off, touching no store" do
      declare { static_rule :new_checkout, fallthrough_value: true }
      allow(StandardFlags::Runtime).to receive(:store).and_call_original
      expect(value(:new_checkout)).to have_attributes(value: true, reason: "TARGETING_MATCH", rule_id: "fallthrough")
      expect(StandardFlags::Runtime).not_to have_received(:store)
    end

    it "splits by percentage, as a stored rule with the same salt would" do
      declare { static_rule :new_checkout, percentage_bps: 5_000 }
      inside = account_id("new_checkout", 5_000, inside: true)
      outside = account_id("new_checkout", 5_000, inside: false)
      expect(value(:new_checkout, account: inside.to_s)).to have_attributes(value: true, reason: "SPLIT", rule_id: "percentage")
      expect(value(:new_checkout, account: outside.to_s)).to have_attributes(value: false, reason: "DEFAULT")
    end

    it "serves before the store has ever loaded, and stays below the ENV pin" do
      declare { static_rule :ai_assistant, status: :stopped, stop_value: false }
      runtime_on
      allow(store).to receive(:revision).and_raise(StandardFlags::Runtime::StoreError.new("down", cause_class: "PG::ConnectionBad"))
      expect(value(:ai_assistant)).to have_attributes(value: false, reason: "KILL_SWITCH", rule_id: "stopped")
      set_env("STANDARD_FLAGS_AI_ASSISTANT" => "on")
      expect(value(:ai_assistant)).to have_attributes(value: true, reason: "ENV_PIN")
    end

    it "with precedence :over, beats a stored rule, which diagnostics flag as never served" do
      declare { static_rule :new_checkout, fallthrough_value: true }
      runtime_on
      store.put_rule(:new_checkout, status: :running, fallthrough_value: false)
      expect(value(:new_checkout).value).to be(true)
      report = StandardFlags::Diagnostics.report
      expect(report[:static]).to eq([ { key: :new_checkout, status: "running", precedence: :over, serving: true } ])
      expect(report[:runtime][:warnings]).to eq([ "stored rule for :new_checkout is never served: a static rule in code takes " \
                                                  "precedence (precedence :over); Pause it and remove its members to clear this" ])
    end

    describe "with precedence :under" do
      before do
        declare { static_rule :strict_gates, fallthrough_value: :sensor, precedence: :under }
        runtime_on
        StandardFlags.config.authorize = ->(*) { true }
      end

      it "yields to a stored rule once an operation starts one" do
        expect(value(:strict_gates).value).to eq(:sensor)
        expect(ops::SetValue.call(:strict_gates, value: :on, actor: system, reason: "enforce")).to be_success
        expect(value(:strict_gates).value).to eq(:on)
        expect(StandardFlags::Diagnostics.report[:static].sole).to include(serving: false)
      end

      it "creates the stored rule with the static rule's salt, so taking over at the same percentage moves no unit" do
        declare { static_rule :new_checkout, percentage_bps: 5_000, precedence: :under }
        runtime_on
        before = (1..200).map { |id| value(:new_checkout, account: id.to_s).value }
        expect(ops::Ramp.call(:new_checkout, bps: 5_000, actor: system, reason: "take over")).to be_success
        expect(ops::Start.call(:new_checkout, actor: system, reason: "take over")).to be_success
        expect(store.rule(:new_checkout)).to have_attributes(salt: "new_checkout", hash_version: 2)
        StandardFlags::Runtime.expire!
        expect((1..200).map { |id| value(:new_checkout, account: id.to_s) }.map(&:value)).to eq(before)
        expect(value(:new_checkout, account: account_id("new_checkout", 5_000, inside: true).to_s).rule_id).to eq("percentage")
      end

      it "comes back when the stored rule pauses" do
        ops::SetValue.call(:strict_gates, value: :on, actor: system, reason: "enforce")
        expect(ops::Pause.call(:strict_gates, actor: system, reason: "back to code")).to be_success
        expect(value(:strict_gates).value).to eq(:sensor)
        expect(StandardFlags::Diagnostics.report[:flags].find { |row| row[:key] == :strict_gates }[:rule_status]).to eq("running")
      end
    end
  end

  describe "writes" do
    before do
      declare do
        static_rule :new_checkout, fallthrough_value: true
        static_rule :strict_gates, fallthrough_value: :sensor, precedence: :under
      end
      runtime_on
    end

    it "refuses every write to a flag whose static rule has precedence :over" do
      result = ops::Ramp.call(:new_checkout, bps: 100, actor: system, reason: "x")
      expect(result).to have_attributes(code: :static_rule, errors: [ "flag :new_checkout has a static rule in code (precedence :over), " \
                                                                       "so a stored rule would never serve; change it in config/flags.rb" ])
      expect(ops::AddMembers.call(:new_checkout, keys: %w[1], actor: system, reason: "x").code).to eq(:static_rule)
      expect(store.rule(:new_checkout)).to be_nil
    end

    it "lets Pause, Stop and RemoveMembers clear a shadowed stored rule down, which clears the warning" do
      store.put_rule(:new_checkout, status: :running, fallthrough_value: false)
      store.add_member(rule: :new_checkout, unit: :account, unit_key: "acct-1", value: true)
      warnings = lambda do
        StandardFlags::Runtime.expire!
        StandardFlags::Diagnostics.report[:runtime][:warnings]
      end
      expect(warnings.call.sole).to start_with("stored rule for :new_checkout is never served")
      expect(ops::RemoveMembers.call(:new_checkout, keys: %w[acct-1], actor: system, reason: "erasure")).to be_success
      expect(ops::Pause.call(:new_checkout, actor: system, reason: "x")).to be_success
      expect(warnings.call).to eq([])
      expect([ ops::Stop.call(:new_checkout, serve: false, actor: system, reason: "x").success?, value(:new_checkout).value ]).to eq([ true, true ])
    end

    it "lets Restore skip it" do
      result = ops::Restore.call(at: Time.now.utc - 60, keys: %w[new_checkout], reason: "x", trail: RestoreHelpers::RecordingTrail.new.tap(&:stop))
      expect(result.value[:entries].sole).to include(status: "skipped", notes: [ "static rule in code (precedence :over); skipped" ])
    end
  end

  it "shows the rule in diagnostics with runtime rules off" do
    declare { static_rule :new_checkout, status: :stopped, stop_value: true }
    report = StandardFlags::Diagnostics.report
    expect(report[:flags].find { |r| r[:key] == :new_checkout }).to include(value: true, rule_status: "stopped")
    expect(report[:static]).to eq([ { key: :new_checkout, status: "stopped", precedence: :over, serving: true } ])
    expect(report).not_to have_key(:runtime)
  end

  it "shows the rule in flags:list and the MCP tools with runtime rules off" do
    declare { static_rule :new_checkout, status: :stopped, stop_value: true }
    expect(StandardFlags::Tooling::List.new.render.lines.map(&:split)).to include(%w[new_checkout flag true STATIC - 2027-01-01 stopped (static)])
    StandardFlags.config.authorize = ->(*) { true }
    flag = StandardFlags::MCP.tool("get_flag").call({ "key" => "new_checkout" }, actor: system)
    expect(flag).to include("static" => { "status" => "stopped", "precedence" => "over", "serving" => true })
    expect(flag["evaluation"]).to include("source" => "static_rule", "rule_id" => "stopped")
  end

  it "keeps a shadowed stored rule's status out of flags:list, which shows the static one" do
    declare { static_rule :new_checkout, fallthrough_value: true }
    runtime_on
    store.put_rule(:new_checkout, status: :paused)
    expect(StandardFlags::Tooling::List.new.rows.find { |row| row.first == "new_checkout" }.last).to eq("running (static)")
  end

  it "joins the unit key to the memo key, as runtime rules do, with runtime rules off" do
    define_flags do
      unit :account, from: ->(ctx) { ctx.account }, key: ->(account) { account.respond_to?(:call) ? account.call : account }
      flag :new_checkout, owner: "payments", remove_by: "2027-01-01", final: true, unit: :account
      static_rule :new_checkout, percentage_bps: 5_000
    end
    inside = account_id("new_checkout", 5_000, inside: true).to_s
    outside = account_id("new_checkout", 5_000, inside: false).to_s
    current = inside
    context = StandardFlags::Context.new(actors: { account: -> { current } })
    StandardFlags::Memo.start!
    first = StandardFlags.on?(:new_checkout, for: context)
    current = outside
    expect([ first, StandardFlags.on?(:new_checkout, for: context) ]).to eq([ true, false ])
  ensure
    StandardFlags::Memo.stop!
  end

  it "refuses with_rule and with_members on a flag whose static rule has precedence :over" do
    declare { static_rule :new_checkout, fallthrough_value: true }
    expect { StandardFlags::Testing.rule(:new_checkout, percentage: 10_000) }.to raise_error(ArgumentError, /static rule with precedence :over/)
    expect { StandardFlags::Testing.members(:new_checkout, %w[1]) }.to raise_error(ArgumentError, /use with_flag/)
  end

  it "is refused at boot on a hash version 1 flag with both a percentage and weights" do
    expect do
      define_flags do
        unit :account, from: ->(ctx) { ctx.account }
        experiment :home_hero, owner: "growth", variants: %w[control savings], unit: :account, bucketing: { version: 1, salt: "old" }
        static_rule :home_hero, percentage_bps: 5_000, variant_weights: { control: 5_000, savings: 5_000 }
      end
    end.to raise_error(StandardFlags::DefinitionError, /static_rule :home_hero .*percentage or variant weights, not both/)
  end
end
