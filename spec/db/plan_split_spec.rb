require "spec_helper"

# The split check's ledger reads on Postgres: the claim writes
# first_exposed_at once and a change of value never moves it, the store
# counts units first seen since a time by value, and the check holds a plan
# whose rollout units go missing.
RSpec.describe "the plan split check on Postgres", :db, :plans, registry: PlanHelpers::SPLIT_REGISTRY do
  let(:models) { StandardFlags::Runtime::Models }
  let(:store) { StandardFlags::Runtime.store }

  before do
    require "standard_flags/runtime/active_record_store"
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.error_reporter = ->(*) { nil }
    travel_to Time.utc(2026, 12, 1, 9)
  end

  def rule = store.load.rules.find { |candidate| candidate.key == :logged_checkout }

  def visit(keys)
    keys.each { |key| StandardFlags.on?(:logged_checkout, for: for_account(key)) }
    StandardFlags::Memo.clear!
  end

  def units(prefix, count) = (1..count).map { |i| "#{prefix}-#{i}" }

  it "writes first_exposed_at with the row and never moves it when the value changes" do
    op!(plan_ops::Ramp, :logged_checkout, bps: 0)
    op!(plan_ops::Start, :logged_checkout)
    visit(units("u", 200))
    first = models::Exposure.order(:unit_key).pluck(:unit_key, :first_exposed_at).to_h
    travel 3_600
    op!(plan_ops::Ramp, :logged_checkout, bps: 10_000)
    visit(units("u", 200))
    expect(models::Exposure.distinct.pluck(:value)).to eq(%w[on])
    expect(models::Exposure.order(:unit_key).pluck(:unit_key, :first_exposed_at).to_h).to eq(first)
    expect(models::Exposure.where("exposed_at > first_exposed_at").count).to eq(200)
  end

  it "counts only the units first seen since a time, by value" do
    id = op!(plan_ops::StartPlan, :ramp, target: :logged_checkout).value[:run][:id]
    visit(units("early", 500))
    travel 60
    op!(plan_ops::AdvancePlan, id)
    since = Time.now.utc
    travel 60
    visit(units("early", 500))
    late = units("late", 500)
    visit(late)
    on = late.count { |key| StandardFlags::Bucket.v2("rollout", rule.salt, key) < 1_000 }
    expect(store.first_seen_counts(rule_id: rule.id, epoch: rule.exposure_epoch, since: since))
      .to eq({ "on" => on, "off" => 500 - on }.reject { |_, count| count.zero? })
  end

  it "holds a plan whose rollout units go missing from the ledger" do
    id = op!(plan_ops::StartPlan, :wide, target: :logged_checkout).value[:run][:id]
    travel 60
    op!(plan_ops::AdvancePlan, id)
    travel StandardFlags::Plans::SplitCheck.settle
    salt = rule.salt
    units("lost", 2_000).reject { |key| StandardFlags::Bucket.v2("rollout", salt, key) < 5_000 }.each do |key|
      models::Exposure.create!(rule_id: rule.id, epoch: 1, unit: "account", unit_key: key, value: "off",
                               exposed_at: Time.now.utc, first_exposed_at: Time.now.utc)
    end
    expect(actions(tick!)).to eq([ :halted ])
    expect(StandardFlags::Plans::PlanRunRecord.find(id)).to have_attributes(halt_cause: "srm", halt_action: "hold")
  end
end
