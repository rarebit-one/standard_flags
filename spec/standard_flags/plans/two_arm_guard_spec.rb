require "spec_helper"

RSpec.describe StandardFlags::Plans::TwoArmGuard do
  let(:stage) { instance_double(StandardFlags::Plans::Stage) }

  def guard(arms, **options)
    described_class.new(name: :versus, counts: ->(_stage) { arms }, **options)
  end

  def arms(treatment, control)
    { treatment: { trials: treatment.first, events: treatment.last }, control: { trials: control.first, events: control.last } }
  end

  it "trips once the treatment is shown worse than control by more than the allowed increase" do
    verdict = guard(arms([ 1000, 100 ], [ 1000, 50 ])).check(stage)
    expect(verdict).to have_attributes(status: :trip, sequential: true, counts: arms([ 1000, 100 ], [ 1000, 50 ]))
    expect(verdict.detail).to start_with("treatment 10.00% vs control 5.00% (allowed increase 0.00%): e-value ")
  end

  it "passes a treatment no worse than control, or within the allowed increase" do
    expect(guard(arms([ 3000, 150 ], [ 3000, 180 ])).check(stage)).to be_pass
    expect(guard(arms([ 1000, 100 ], [ 1000, 50 ]), max_increase: 0.05).check(stage)).to be_pass
  end

  it "is thin until both arms have min_trials, and the arms min_events between them" do
    expect(guard(arms([ 29, 20 ], [ 500, 1 ])).check(stage)).to have_attributes(status: :thin, detail: "treatment has 29 of 30 trials")
    expect(guard(arms([ 900, 6 ], [ 100, 3 ])).check(stage)).to have_attributes(status: :thin, detail: "9 of 10 events across both arms")
    expect(guard(arms([ 900, 6 ], [ 100, 3 ]), min_events: 0).check(stage)).not_to be_thin
  end

  it "refuses counts that aren't two arms" do
    expect { guard({ trials: 10, events: 1 }).check(stage) }.to raise_error(StandardFlags::Error, /treatment must return/)
    expect { guard(nil).check(stage) }.to raise_error(StandardFlags::Error, /treatment:, control:/)
  end
end
