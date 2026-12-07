require "spec_helper"

RSpec.describe StandardFlags::Plans::ThresholdGuard do
  let(:stage) { instance_double(StandardFlags::Plans::Stage) }

  def guard(value)
    described_class.new(name: :latency, value: ->(_stage) { value }, max: 0.8)
  end

  it "over a number, trips above max, says it isn't sequential, and is thin with no value" do
    expect(guard(0.9).check(stage)).to have_attributes(status: :trip, sequential: false, detail: "0.9 (ceiling 0.8; not sequential)")
    expect(guard(0.5).check(stage)).to be_pass
    expect(guard(nil).check(stage)).to have_attributes(status: :thin, detail: "no value yet")
    expect { guard("fast").check(stage) }.to raise_error(StandardFlags::Error, /must be a number/)
  end
end
