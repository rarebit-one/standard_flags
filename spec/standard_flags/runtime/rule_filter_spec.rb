require "spec_helper"
require "standard_health/check"

# config.rule_filter: drops stored rules that break app policy at load.
RSpec.describe StandardFlags::Runtime::RuleFilter, ".apply", registry: RuntimeHelpers::REGISTRY do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }
  let(:seen) { [] }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    store.put_rule(:ai_assistant, status: :running, fallthrough_value: false)
    store.put_rule(:new_checkout, status: :running, fallthrough_value: true)
  end

  def filter(&verdict)
    calls = seen
    StandardFlags.config.rule_filter = lambda do |rule, definition|
      calls << [ rule.key, definition&.key ]
      verdict.call(rule, definition)
    end
  end

  # An app policy: a kill switch may be thrown from the database, but no
  # stored rule may turn :new_checkout on for everyone.
  def policy
    filter { |rule, _| "a stored rule may not serve it on to everyone" if rule.key == :new_checkout && rule.fallthrough_value == "on" }
  end

  # Loads the rules, then (after an unrelated write) loads them again.
  def reload_twice
    StandardFlags::Runtime.snapshot
    store.put_rule(:ai_assistant, fallthrough_value: true)
    StandardFlags::Runtime.expire!
    expect(StandardFlags::Runtime.snapshot.revision).to eq(store.revision)
  end

  def value(key)
    StandardFlags.evaluate(key, for: for_account("acct-1"))
  end

  it "keeps every rule by default" do
    expect(StandardFlags.config.rule_filter).to be_nil
    expect(value(:new_checkout)).to have_attributes(value: true, rule_id: "fallthrough")
  end

  it "refuses a filter that can't be called" do
    expect { StandardFlags.config.rule_filter = "nope" }.to raise_error(ArgumentError, /call\(rule, definition\)/)
  end

  it "drops a rule that violates the policy, so its flag serves its code default; the rest still serve" do
    policy
    expect(value(:new_checkout)).to have_attributes(value: false, reason: "DEFAULT", rule_id: nil)
    expect(value(:ai_assistant)).to have_attributes(value: false, reason: "KILL_SWITCH")
    expect(seen).to contain_exactly([ :ai_assistant, :ai_assistant ], [ :new_checkout, :new_checkout ])
  end

  it "takes false (a generic reason), and keeps the rule only for nil or true" do
    filter { |rule, _| rule.key == :new_checkout ? false : true }
    expect(StandardFlags::Runtime.snapshot.dropped).to eq(new_checkout: "refused by config.rule_filter")
    expect(StandardFlags::Runtime.snapshot.rules.keys).to eq([ :ai_assistant ])
  end

  it "drops on any other answer, reporting it once as malformed" do
    errors = collect_errors { filter { |rule, _| rule.key == :new_checkout ? :drop : nil } && StandardFlags::Runtime.snapshot }
    expect(StandardFlags::Runtime.snapshot.dropped).to eq(new_checkout: "config.rule_filter returned a Symbol, which drops")
    expect(errors.reports.map { |r| r[:error].message }.grep(/rule_filter/))
      .to eq([ "config.rule_filter returned a Symbol; return nil or true to keep a rule, false or a message to drop it" ])
  end

  it "keeps a kill switch's stored rule when the filter raises, and warns" do
    filter { raise IOError, "policy down" }
    errors = collect_errors { StandardFlags::Runtime.snapshot }
    expect(value(:ai_assistant)).to have_attributes(value: false, reason: "KILL_SWITCH", rule_id: "fallthrough")
    expect(StandardFlags::Runtime.snapshot).to have_attributes(dropped: { new_checkout: "config.rule_filter raised IOError" },
                                                               filter_failed: { ai_assistant: "config.rule_filter raised IOError" })
    expect(StandardFlags::Diagnostics.report[:runtime][:warnings]).to include(
      "config.rule_filter raised IOError for kill switch :ai_assistant; its stored rule was kept (a kill switch's filter fails open)"
    )
    expect(errors.errors_of(IOError).size).to eq(2)
  end

  it "passes nil as the definition of an undeclared rule" do
    store.put_rule(:mystery, status: :draft)
    filter { nil }
    StandardFlags::Runtime.snapshot
    expect(seen).to include([ :mystery, nil ])
  end

  it "drops the rule, and reports once, when the filter raises" do
    filter { |rule, _| raise IOError, "policy down" if rule.key == :new_checkout }
    errors = collect_errors { reload_twice }
    expect(value(:new_checkout).reason).to eq("DEFAULT")
    expect(StandardFlags::Runtime.snapshot.dropped).to eq(new_checkout: "config.rule_filter raised IOError")
    # Rails.error merges its execution context in, so only ours is checked.
    expect(errors.reports.select { |r| r[:error].is_a?(IOError) }.map { |r| r[:context] })
      .to contain_exactly(include(flag: "new_checkout", runtime: "rule_filter"))
  end

  it "applies on every load, so a rule that comes into line serves again" do
    policy
    expect(value(:new_checkout).value).to be(false)
    store.put_rule(:new_checkout, fallthrough_value: false)
    StandardFlags::Runtime.expire!
    expect(StandardFlags::Runtime.snapshot.dropped).to eq({})
    expect(value(:new_checkout)).to have_attributes(value: false, rule_id: "fallthrough")
  end

  it "emits rule_dropped once per flag and reason, and logs it" do
    policy
    events = capture_events(/\Arule_dropped\./) { reload_twice }
    expect(events.map(&:last)).to eq([ { key: :new_checkout, reason: "a stored rule may not serve it on to everyone" } ])
    line = StandardFlags::Notifiers::Logger.new(Logger.new(nil)).call("rule_dropped.standard_flags", events.first.last)
    expect(line).to eq("runtime rule for :new_checkout was dropped at load (a stored rule may not serve it on to everyone); " \
                       "the flag serves as if no rule were stored")
  end

  it "lists dropped rules in diagnostics and warns in the health check" do
    policy
    report = StandardFlags::Diagnostics.report
    expect(report[:runtime][:dropped]).to eq([ { key: :new_checkout, reason: "a stored rule may not serve it on to everyone" } ])
    expect(report[:runtime][:rules].map { |rule| rule[:key] }).to eq([ :ai_assistant ])
    expect(report[:flags].find { |row| row[:key] == :new_checkout }[:rule_status]).to eq("dropped")
    expect(report[:status]).to eq(:warn)
    expect(StandardFlags::HealthCheck.new.run).to include(
      status: :ok,
      warnings: [ "runtime rule for :new_checkout was dropped at load (a stored rule may not serve it on to everyone); " \
                  "the flag serves as if no rule were stored" ]
    )
  end

  it "marks the dropped rule in the MCP tools, flags:show and flags:stale" do
    policy
    StandardFlags.config.authorize = ->(*) { true }
    StandardFlags::Runtime.snapshot
    actor = StandardFlags::Actor.system("spec")
    reason = "a stored rule may not serve it on to everyone"
    listed = StandardFlags::MCP.tool("list_flags").call({}, actor: actor)["flags"].select { |f| f["rule"] }.to_h { |f| [ f["key"], f["rule"]["dropped"] ] }
    expect(listed).to eq("ai_assistant" => nil, "new_checkout" => reason)
    expect(StandardFlags::MCP.tool("get_flag").call({ "key" => "new_checkout" }, actor: actor)["rule"]["dropped"]).to eq(reason)
    expect(StandardFlags::Tooling::Show.new("new_checkout").render)
      .to end_with("  dropped at load by config.rule_filter (#{reason}): serving as if no rule were stored")
    expect(StandardFlags::Tooling::Stale.new.runtime_findings)
      .to include("rule :new_checkout is dropped at load by config.rule_filter (#{reason}); fix the rule or the filter")
  end

  it "leaves the write path alone: operations read and change the stored rule" do
    policy
    StandardFlags.config.authorize = ->(*) { true }
    result = StandardFlags::Operations::SetValue.call(:new_checkout, value: false, actor: StandardFlags::Actor.system("spec"), reason: "x")
    expect(result).to be_success
    expect(result.value[:rule]).to include(fallthrough_value: "off")
    expect(value(:new_checkout)).to have_attributes(value: false, rule_id: "fallthrough")
  end
end
