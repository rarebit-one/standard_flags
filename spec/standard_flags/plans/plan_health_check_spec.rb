require "spec_helper"

RSpec.describe StandardFlags::PlanHealthCheck, :plans, registry: PlanHelpers::REGISTRY do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }
  let(:halted) { "plan :careful on flag:new_checkout is halted (hold, manual) since 2026-12-01T09:00:00Z: spec" }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    StandardFlags.config.error_reporter = ->(*) { nil }
    travel_to Time.utc(2026, 12, 1, 9)
  end

  def start_run
    op!(plan_ops::StartPlan, :careful, target: :new_checkout).value[:run][:id]
  end

  def halted_run_id
    start_run.tap { |id| op!(plan_ops::HaltPlan, id, action: :hold) }
  end

  it "is a non-critical standard_health check" do
    expect(described_class.new).to be_a(StandardHealth::Check).and(have_attributes(name: :standard_flags_plans, critical: false))
    expect { described_class.new(warn_as: :warn) }.to raise_error(ArgumentError)
  end

  it "passes with every plan running and ticked" do
    start_run
    tick!
    expect(described_class.new.run).to include(status: :ok).and(satisfy { |row| !row.key?(:warnings) })
  end

  it "warns for each halted plan until it is resumed" do
    id = halted_run_id
    expect(described_class.new.run).to include(status: :ok, warnings: [ halted ])
    op!(plan_ops::ResumePlan, id)
    tick!
    expect(described_class.new.run).not_to have_key(:warnings)
  end

  it "fails on a halted plan with warn_as: :fail" do
    halted_run_id
    expect(described_class.new(warn_as: :fail).run).to include(status: :fail, error: halted, error_class: "StandardFlags::PlanHalted")
  end

  it "warns for a running plan the tick can't move on (review M3)" do
    start_run
    StandardFlags.define { instance_eval(&OperationHelpers::REGISTRY) }
    tick!
    expect(described_class.new.run[:warnings]).to eq([ "plan :careful on flag:new_checkout is stuck: plan :careful is not declared" ])
  end

  it "warns for a running plan nothing has ticked for stale_after" do
    start_run
    travel 30 * 60 + 1
    expect(described_class.new.run[:warnings])
      .to eq([ "plan :careful on flag:new_checkout has not been ticked since 2026-12-01T09:00:00Z; is StandardFlags::PlanTickJob scheduled?" ])
    expect(described_class.new(stale_after: 3_600).run).not_to have_key(:warnings)
  end

  it "warns when the runs can't be read" do
    allow(StandardFlags::Plans.store).to receive(:runs).and_raise(StandardFlags::Runtime::StoreError.new("x", cause_class: "PG::UndefinedTable"))
    expect(described_class.new.run[:warnings]).to eq([ "plan runs could not be read (PG::UndefinedTable)" ])
  end

  describe StandardFlags::HealthCheck do
    it "carries the plan warnings on the flags row once a plan is declared" do
      halted_run_id
      expect(described_class.new.run).to include(status: :ok, warnings: [ halted ])
    end

    it "never reads the plan runs when no plan is declared" do
      StandardFlags.define { instance_eval(&OperationHelpers::REGISTRY) }
      expect(StandardFlags::Plans).not_to receive(:health_warnings)
      expect(described_class.new.run).to include(status: :ok)
    end
  end
end
