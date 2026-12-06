require "spec_helper"

RSpec.describe StandardFlags::Testing::LegacyEquivalence do
  before do
    define_flags do
      kill_switch :ai_assistant, owner: "assistant", env: "ACME_LEGACY_DISABLED", inverted: true
      flag :new_checkout, owner: "payments", remove_by: "2027-01-01", final: true, env: "ACME_CHECKOUT",
                          default: { "staging" => true }, forbidden_in: %w[production]
    end
  end

  let(:values) { [ nil, "", "true", "TRUE", "1", "false", "maybe" ] }
  let(:environments) { %w[staging production] }

  def table(key, var, &old_reader)
    described_class.check(key, var: var, values: values, environments: environments, &old_reader)
  end

  it "agrees with an old reader the strict parser reads the same way" do
    result = table(:ai_assistant, "ACME_LEGACY_DISABLED") { |value, _env| !%w[true 1].include?(value.to_s.strip.downcase) }
    expect(result.rows.size).to eq(14)
    expect(result).to be_match
  end

  it "lists every row where an exact reader differs, with the reason" do
    result = table(:ai_assistant, "ACME_LEGACY_DISABLED") { |value, _env| value != "true" }
    expect(result.mismatches.map { |row| [ row.environment, row.value, row.legacy, row.flag, row.reason ] })
      .to eq([ [ "staging", "TRUE", true, false, "KILL_SWITCH" ], [ "staging", "1", true, false, "KILL_SWITCH" ],
               [ "production", "TRUE", true, false, "KILL_SWITCH" ], [ "production", "1", true, false, "KILL_SWITCH" ] ])
  end

  it "evaluates per environment, through the code default and the guard" do
    result = table(:new_checkout, "ACME_CHECKOUT") { |value, env| env == "staging" && (value.nil? || value == "true") }
    expect(result.mismatches.map { |row| [ row.environment, row.value ] })
      .to eq([ [ "staging", "" ], %w[staging TRUE], %w[staging 1], %w[staging maybe] ])
    expect(result.rows.select { |row| row.environment == "production" }.map(&:reason).uniq).to eq([ "DISABLED" ])
  end

  it "renders a table marking mismatches" do
    environments.replace(%w[staging])
    values.replace([ nil, "1" ])
    expect(table(:ai_assistant, "ACME_LEGACY_DISABLED") { |value, _env| value != "true" }.render.lines.map(&:split))
      .to eq([ %w[environment ACME_LEGACY_DISABLED legacy flag reason], %w[staging (unset) on on DEFAULT],
               %w[staging "1" on off KILL_SWITCH MISMATCH] ])
  end

  it "ignores test overrides and reports nothing" do
    StandardFlags::Testing.override(:ai_assistant, false)
    errors = collect_errors { table(:ai_assistant, "ACME_LEGACY_DISABLED") { true } }
    expect(errors.reports).to be_empty
    expect(table(:ai_assistant, "ACME_LEGACY_DISABLED") { true }.rows.first.reason).to eq("DEFAULT")
  end

  it "includes a static rule, which is code, so a table can't hide what it serves" do
    define_flags do
      kill_switch :ai_assistant, owner: "assistant", env: "ACME_LEGACY_DISABLED", inverted: true
      static_rule :ai_assistant, status: :stopped, stop_value: false
    end
    result = table(:ai_assistant, "ACME_LEGACY_DISABLED") { |value, _env| value != "true" }
    unset = result.rows.find { |row| row.value.nil? }
    expect(unset).to have_attributes(flag: false, reason: "KILL_SWITCH", legacy: true)
    expect(result).not_to be_match
  end

  it "refuses a variable the flag doesn't read, an unknown flag, and no block" do
    expect { table(:ai_assistant, "OTHER") { true } }.to raise_error(ArgumentError, ":ai_assistant does not read OTHER; list it in env:")
    expect { table(:nope, "OTHER") { true } }.to raise_error(ArgumentError, "unknown flag :nope")
    expect { described_class.check(:ai_assistant, var: "ACME_LEGACY_DISABLED", values: [], environments: []) }
      .to raise_error(ArgumentError, /pass the old reader as a block/)
  end

  it "backs expect_legacy_equivalence, which fails with the table" do
    expect(expect_legacy_equivalence(:ai_assistant, var: "ACME_LEGACY_DISABLED", values: [ "true" ], environments: %w[test]) { false })
      .to be_match
    expect do
      expect_legacy_equivalence(:ai_assistant, var: "ACME_LEGACY_DISABLED", values: [ "1" ], environments: %w[test]) { |v, _| v != "true" }
    end.to raise_error(RSpec::Expectations::ExpectationNotMetError, /ai_assistant differs from the legacy reader of ACME_LEGACY_DISABLED:\n.*MISMATCH/m)
  end
end
