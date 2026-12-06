require "spec_helper"

RSpec.describe StandardFlags::Definition, "#legacy_planned?" do
  before do
    define_flags do
      kill_switch :ai_assistant, owner: "assistant", env: "ACME_LEGACY_DISABLED", inverted: true, env_legacy_until: "2027-03-01"
      flag :new_checkout, owner: "payments", remove_by: "2027-01-01", final: true, env: "ACME_CHECKOUT"
    end
    set_env("ACME_LEGACY_DISABLED" => "true", "ACME_CHECKOUT" => "on")
  end

  let(:definition) { StandardFlags.registry[:ai_assistant] }

  it "holds through the date (UTC) and needs a legacy env: name" do
    expect(definition.legacy_planned?(Date.new(2027, 3, 1))).to be(true)
    expect(definition.legacy_planned?(Date.new(2027, 3, 2))).to be(false)
    expect(StandardFlags.registry[:new_checkout].legacy_planned?).to be(false)
    expect { described_class.new(:flag, :x, owner: "o", permanent: true, env_legacy_until: "2027-01-01") }
      .to raise_error(StandardFlags::DefinitionError, "flag :x env_legacy_until: needs a legacy env: name")
    expect { described_class.new(:kill_switch, :x, owner: "o", env: "X_OFF", env_legacy_until: "soon") }
      .to raise_error(StandardFlags::DefinitionError, /env_legacy_until: "soon" is not a YYYY-MM-DD date/)
  end

  it "keeps a planned rename out of the health warnings until the date, then calls it overdue" do
    report = StandardFlags::Diagnostics.report(today: Date.new(2027, 1, 1))
    expect(report[:legacy_env_vars]).to include(include(flag: :ai_assistant, planned: true, planned_until: "2027-03-01"),
                                                include(flag: :new_checkout, planned: false, planned_until: nil))
    expect(StandardFlags::Diagnostics.warnings(report).grep(/ACME/)).to eq([ "ACME_CHECKOUT for :new_checkout is deprecated; rename to STANDARD_FLAGS_NEW_CHECKOUT" ])
    late = StandardFlags::Diagnostics.report(today: Date.new(2027, 3, 2))
    expect(StandardFlags::Diagnostics.warnings(late).grep(/ACME_LEGACY/))
      .to eq([ "ACME_LEGACY_DISABLED for :ai_assistant is deprecated; rename to STANDARD_FLAGS_AI_ASSISTANT (planned by 2027-03-01, now overdue)" ])
  end

  it "decides planned on the UTC date, whatever the local date" do
    allow(Time).to receive(:now).and_return(Time.utc(2027, 3, 1, 23))
    allow(Date).to receive(:today).and_return(Date.new(2027, 3, 2)) # a zone already on the next day
    expect(StandardFlags::Diagnostics.report[:legacy_env_vars]).to include(include(flag: :ai_assistant, planned: true))
  end

  it "logs the deprecation once more when a process runs past the date" do
    allow(Time).to receive(:now).and_return(Time.utc(2027, 3, 1, 12))
    first = capture_events(/\Alegacy_env\./) { StandardFlags.evaluate(:ai_assistant) }
    allow(Time).to receive(:now).and_return(Time.utc(2027, 3, 2, 12))
    second = capture_events(/\Alegacy_env\./) { 2.times { StandardFlags.evaluate(:ai_assistant) } }
    expect(first.sole.last).to include(planned_until: "2027-03-01")
    expect(second.sole.last).not_to have_key(:planned_until)
  end

  it "logs a planned rename at info, not as deprecated" do
    allow(Time).to receive(:now).and_return(Time.utc(2027, 1, 1))
    events = capture_events(/\Alegacy_env\./) { StandardFlags.evaluate(:ai_assistant) }
    expect(events.sole.last).to include(planned_until: "2027-03-01")
    logger = instance_double(Logger, info: nil)
    StandardFlags::Notifiers::Logger.new(logger).call("legacy_env.standard_flags", events.sole.last)
    expect(logger).to have_received(:info)
      .with("[standard_flags] legacy ACME_LEGACY_DISABLED for :ai_assistant is planned for rename to STANDARD_FLAGS_AI_ASSISTANT by 2027-03-01")
  end
end
