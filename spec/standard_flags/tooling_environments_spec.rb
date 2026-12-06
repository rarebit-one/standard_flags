require "spec_helper"

# flags:list ENVS=: code defaults per environment.
RSpec.describe StandardFlags::Tooling::List, "#rows" do
  before do
    define_flags do
      kill_switch :ai_assistant, owner: "assistant"
      flag :new_checkout, owner: "payments", remove_by: "2027-03-01", final: true,
                          default: { "staging" => true, "development" => true }, forbidden_in: %w[production]
      mode :strict_gates, owner: "platform", preset: :sensor, default: { "qa" => :sensor }, permanent: true
    end
  end

  it "lists each flag's code default per environment, forbidden ones marked" do
    lines = described_class.new(environments: %w[staging production]).render.lines.map { |line| line.split(/\s{2,}/).map(&:strip) }
    expect(lines).to eq([ %w[key kind staging production remove_by],
                          [ "ai_assistant", "kill_switch", "true", "true", "-" ],
                          [ "new_checkout", "flag", "true", "false (forbidden)", "2027-03-01" ],
                          [ "strict_gates", "mode", "off", "off", "permanent" ] ])
  end

  it "takes :all, every environment the registry names plus the current one" do
    expect(described_class.environments(StandardFlags.registry)).to eq(%w[development production qa staging test])
    expect(described_class.new(environments: :all).headers).to eq(%w[key kind development production qa staging test remove_by])
  end

  it "ignores ENV pins and runtime rules, which belong to one process" do
    set_env("STANDARD_FLAGS_AI_ASSISTANT" => "off")
    with_rule(:new_checkout, fallthrough: false)
    expect(described_class.new(environments: %w[staging]).rows.to_h { |row| [ row[0], row[2] ] })
      .to eq("ai_assistant" => "true", "new_checkout" => "true", "strict_gates" => "off")
  end
end
