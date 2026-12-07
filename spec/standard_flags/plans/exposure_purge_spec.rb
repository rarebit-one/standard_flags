require "spec_helper"

# Exposure purges (4b) delete a stopped rule's old exposures. A stopped flag
# that a running or halted plan still targets keeps them: the plan may
# resume, and the ledger is its evidence.
RSpec.describe StandardFlags::Runtime, ".purge_exposures!", :plans, registry: PlanHelpers::REGISTRY do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    StandardFlags.config.error_reporter = ->(*) { nil }
    StandardFlags.config.exposure_retention = 86_400
    travel_to Time.utc(2026, 12, 1, 9)
  end

  # A plan on :new_checkout, held because a person stopped the flag, with
  # one exposure older than the retention.
  def held_plan_on_stopped_flag
    run_id = op!(plan_ops::StartPlan, :quick, target: :new_checkout).value[:run][:id]
    op!(plan_ops::Stop, :new_checkout, serve: false)
    tick!
    store.put_exposure(:new_checkout, unit: :account, unit_key: "1", value: true, exposed_at: Time.now.utc - (2 * 86_400))
    run_id
  end

  it "spares a stopped flag a halted plan targets" do
    run_id = held_plan_on_stopped_flag
    expect(current_run(run_id).status).to eq("halted")
    expect(described_class.purge_exposures!).to eq({})
    expect(store.exposure_rows.size).to eq(1)
  end

  it "purges it once the plan is cancelled" do
    run_id = held_plan_on_stopped_flag
    op!(plan_ops::CancelPlan, run_id)
    expect(described_class.purge_exposures!).to eq(new_checkout: 1)
  end

  it "purges nothing, and raises, when the plan runs can't be read" do
    held_plan_on_stopped_flag
    allow(StandardFlags::Plans.store).to receive(:runs).and_raise(StandardFlags::Runtime::StoreError, "plan run list failed")
    expect { described_class.purge_exposures! }.to raise_error(StandardFlags::Runtime::StoreError)
    expect(store.exposure_rows.size).to eq(1)
  end

  it "reads no plan runs when no rule is stopped" do
    op!(plan_ops::StartPlan, :quick, target: :new_checkout)
    expect(StandardFlags::Plans).not_to receive(:active_flag_keys)
    expect(described_class.purge_exposures!).to eq({})
  end
end
