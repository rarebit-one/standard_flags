require "spec_helper"

RSpec.describe StandardFlags::Plans::SequentialGuard, :plans, registry: PlanHelpers::REGISTRY do
  let(:stage) { instance_double(StandardFlags::Plans::Stage) }

  def guard(counts, max_rate: 0.05, **options)
    described_class.new(name: :failures, max_rate: max_rate, counts: ->(_stage) { counts }, **options)
  end

  it "trips once the rate is shown to be above the ceiling, with its e-value" do
    verdict = guard({ trials: 300, events: 30 }).check(stage)
    expect(verdict).to have_attributes(status: :trip, sequential: true, counts: { trials: 300, events: 30 })
    expect(verdict.statistic).to eq(e_value: 113.0847, boundary: 20.0)
    expect(verdict.detail).to eq("30/300 = 10.00% against a ceiling of 5.00%: e-value 113 (halts at 20)")
  end

  it "passes while the evidence is short of the boundary, even above the ceiling" do
    expect(guard({ trials: 100, events: 9 }).check(stage)).to be_pass
  end

  it "refuses a ceiling too small for its prior to measure" do
    expect { guard({ trials: 1, events: 0 }, max_rate: 1e-9) }.to raise_error(StandardFlags::DefinitionError, /prior_strength/)
  end

  it "is thin below min_trials, and takes its own alpha" do
    expect(guard({ trials: 4, events: 4 }, min_trials: 5).check(stage)).to have_attributes(status: :thin, detail: "4 of 5 trials")
    expect(guard({ trials: 300, events: 30 }, alpha: 0.001).check(stage)).to be_pass
  end

  describe "in a plan" do
    let(:store) { StandardFlags::Runtime::MemoryStore.new }

    before do
      StandardFlags.config.runtime_rules = true
      StandardFlags.config.runtime_store = store
      StandardFlags.config.error_reporter = ->(*) { nil }
      StandardFlags.define do
        instance_eval(&OperationHelpers::REGISTRY)
        plan :watched, stages: [ 100, 10_000 ], bake: 3_600,
                       guards: [ { name: :failures, max_rate: 0.05, counts: ->(_stage) { PlanHelpers::METRICS.fetch(:counts) } } ]
      end
      travel_to Time.utc(2026, 12, 1, 9)
      op!(plan_ops::StartPlan, :watched, target: :new_checkout)
    end

    it "pauses the flag on harm, keeping the e-value in the evidence" do
      PlanHelpers::METRICS[:counts] = { trials: 300, events: 30 }
      expect(actions(tick!)).to eq([ :halted ])
      expect(StandardFlags::Plans.store.runs.first).to have_attributes(halt_cause: "harm", halt_action: "pause")
      expect(store.rule(:new_checkout).status).to eq("paused")
    end

    it "lets a stage with too little evidence of harm bake on" do
      PlanHelpers::METRICS[:counts] = { trials: 10, events: 2 }
      expect(actions(tick!)).to eq([ :baking ])
    end
  end
end
