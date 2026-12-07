require "spec_helper"

# Imported rows keep their exposed_at as first_exposed_at, so rows exposed
# during a plan's stage would count as its evidence (review P3: an import
# mid-stage held the plan as srm). Applying is refused while a running or
# halted plan targets the flag; a dry run names the plan.
RSpec.describe StandardFlags::Exposures::Import, ".call", :plans, registry: proc {
  instance_eval(&PlanHelpers::REGISTRY)
  flag :logged_checkout, owner: "payments", remove_by: "2099-01-01", final: true, unit: :account, log_exposure: true
} do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }
  let(:rows) { (1..40).map { |i| [ "imp-#{i}", "on", (Time.now.utc - 30).iso8601(6) ] } }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    StandardFlags.config.error_reporter = ->(*) { nil }
    travel_to Time.utc(2026, 12, 1, 9)
    source = rows
    StandardFlags.config.exposure_source(:old_ledger, key: :logged_checkout) { |_since| source }
  end

  def import(**options)
    described_class.call("old_ledger", reason: "move ledger", **options)
  end

  def start_plan
    op!(plan_ops::StartPlan, :quick, target: :logged_checkout).value[:run][:id]
  end

  it "refuses to apply while a running plan targets the flag, naming CancelPlan, and inserts nothing" do
    run_id = start_plan
    expect { import(apply: true) }
      .to raise_error(described_class::PlanActive, "plan :quick (run #{run_id}) is running on flag:logged_checkout; imported " \
                                                    "rows exposed during its stage would count as its evidence, so cancel " \
                                                    "the plan (CancelPlan) first")
    expect(store.exposure_rows(:logged_checkout)).to be_empty
  end

  it "refuses to apply while a halted plan targets the flag" do
    op!(plan_ops::HaltPlan, start_plan)
    expect { import(apply: true) }.to raise_error(described_class::PlanActive, /is halted on flag:logged_checkout/)
  end

  it "names the plan in a dry run, which writes nothing" do
    run_id = start_plan
    report = import
    expect(report).to have_attributes(dry_run: true, inserted: 40, plan: "plan :quick (run #{run_id}) is running on flag:logged_checkout")
    expect(report.render).to include("plan :quick (run #{run_id}) is running on flag:logged_checkout; applying is refused " \
                                     "until it is cancelled (CancelPlan)")
    expect(store.exposure_rows(:logged_checkout)).to be_empty
  end

  it "applies once the plan is cancelled" do
    run_id = start_plan
    op!(plan_ops::CancelPlan, run_id)
    report = import(apply: true)
    expect([ report.inserted, report.plan ]).to eq([ 40, nil ])
    expect(report.render).not_to include("CancelPlan")
  end
end
