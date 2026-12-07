require "spec_helper"

RSpec.describe StandardFlags::Plans::Template do
  def declare(**attributes)
    StandardFlags.define do
      unit :account, from: ->(ctx) { ctx.account }
      plan_target :rollout, find: ->(_id) { nil }
      plan :ramp, **attributes
    end.plan(:ramp)
  end

  # The DefinitionError's message, or nil when the plan was accepted.
  def refusal(**attributes)
    declare(**attributes)
    nil
  rescue StandardFlags::DefinitionError => e
    e.message
  end

  def refused(**attributes)
    expect(refusal(**attributes)).to start_with("plan :ramp ")
  end

  it "declares a plan in config/flags.rb" do
    template = declare(stages: [ 100, 1_000, 5_000, 10_000 ], bake: 24 * 3_600, min_sample: 200, description: "the usual")
    expect(template.summary).to eq(name: :ramp, stages: [ 100, 1_000, 5_000, 10_000 ], bake: 86_400.0, min_sample: 200,
                                   guards: [], sequential: {}, srm: true, on_halt: { harm: :pause, thin: :hold, srm: :hold },
                                   target: nil, description: "the usual")
    expect(template).to be_frozen
    expect(template.final_stage?(3)).to be(true)
  end

  it "takes a Duration for bake:" do
    expect(declare(stages: [ 10_000 ], bake: ActiveSupport::Duration.build(7_200)).bake).to eq(7_200.0)
  end

  describe "stages: (R11)" do
    it "caps steps at 50% until the final jump" do
      expect(declare(stages: [ 100, 5_000, 10_000 ], bake: 60).stages).to eq([ 100, 5_000, 10_000 ])
      expect { declare(stages: [ 100, 5_001, 10_000 ], bake: 60) }
        .to raise_error(StandardFlags::DefinitionError, "plan :ramp stages: 5001 is above 50% but not 100%; " \
                                                        "steps are capped at 50% until the final jump")
      refused(stages: [ 1_000, 7_500 ], bake: 60)
    end

    it "must rise, within 1..10,000" do
      bad = [ [], [ 100, 100 ], [ 1_000, 100 ], [ 0, 100 ], [ 100, 10_001 ], [ 1.5 ], "100" ]
      expect(bad.map { |stages| refusal(stages: stages, bake: 60) }).to all(start_with("plan :ramp stages: "))
    end
  end

  it "checks every option" do
    refused(stages: [ 100 ])
    refused(stages: [ 100 ], bake: 0)
    refused(stages: [ 100 ], bake: "3600")
    refused(stages: [ 100 ], bake: 60, min_sample: 0)
    refused(stages: [ 100 ], bake: 60, sample: 5)
    refused(stages: [ 100 ], bake: 60, colour: :red)
    refused(stages: [ 100 ], bake: 60, target: :device)
    expect { StandardFlags.define { plan :"Bad Name", stages: [ 100 ], bake: 60 } }.to raise_error(StandardFlags::DefinitionError, /name must match/)
  end

  describe "on_halt:" do
    it "is one action for every cause, or a Hash over the defaults" do
      expect(declare(stages: [ 100 ], bake: 60, on_halt: :hold).on_halt).to eq(harm: :hold, thin: :hold, srm: :hold)
      template = declare(stages: [ 100 ], bake: 60, on_halt: { thin: "pause" })
      expect(template.on_halt).to eq(harm: :pause, thin: :pause, srm: :hold)
      expect(template.halt_action(:srm)).to eq(:hold)
      refused(stages: [ 100 ], bake: 60, on_halt: :stop)
      refused(stages: [ 100 ], bake: 60, on_halt: { flood: :pause })
      refused(stages: [ 100 ], bake: 60, on_halt: { harm: :stop })
      refused(stages: [ 100 ], bake: 60, on_halt: 3)
      refused(stages: [ 100 ], bake: 60, srm: "yes")
    end
  end

  describe "guards:" do
    let(:counts) { ->(_stage) { { trials: 10, events: 1 } } }

    it "builds each kind of guard from its Hash, and takes any object with name and check" do
      custom = Struct.new(:name) { def check(_stage) = StandardFlags::Plans::Verdict.new(guard: name, status: :pass) }.new(:custom)
      guards = [ { name: :errors, max_rate: 0.1, counts: counts }, { name: :plain, test: :threshold, max_rate: 0.1, counts: counts },
                 { name: :versus, max_increase: 0.01, counts: counts }, { name: :latency, value: ->(_stage) { 0.2 }, max: 0.5 }, custom ]
      template = declare(stages: [ 100 ], bake: 60, guards: guards)
      expect(template.guards.map(&:class)).to eq([ StandardFlags::Plans::SequentialGuard, StandardFlags::Plans::ThresholdGuard,
                                                   StandardFlags::Plans::TwoArmGuard, StandardFlags::Plans::ThresholdGuard, custom.class ])
      expect(template.summary[:sequential]).to eq(errors: true, plain: false, versus: true, latency: false, custom: false)
    end

    it "refuses bad ones" do
      ok = { name: :errors, max_rate: 0.1, counts: counts }
      bad = [ [ :errors ], [ ok.merge(max_rate: 1) ], [ ok.merge(counts: 3) ], [ ok.merge(min_trials: 0) ],
              [ ok.merge(name: "") ], [ ok.merge(colour: 1) ], [ ok, ok ], [ ok.merge(test: :bayes) ], [ ok.merge(alpha: 1) ],
              [ ok.merge(max_rate: 0) ], [ ok.merge(prior_strength: 0) ], [ { name: :v, max_increase: 1, counts: counts } ],
              [ { name: :v, max_increase: 0, counts: counts, prior_scale: 0 } ], [ { name: :l, value: 3, max: 1 } ],
              [ { name: :l, value: ->(_s) { 1 }, max: "1" } ], [ { name: :l, value: ->(_s) { 1 }, max: 1, max_rate: 0.1 } ],
              [ { name: :l, value: ->(_s) { 1 }, max: 1, test: :sequential } ], [ { name: :v, max_increase: 0, counts: counts, min_events: -1 } ] ]
      expect(bad.map { |guards| refusal(stages: [ 100 ], bake: 60, guards: guards) }).to all(start_with("plan :ramp "))
    end
  end

  describe StandardFlags::Plans::ThresholdGuard do
    let(:stage) { instance_double(StandardFlags::Plans::Stage) }

    def guard(counts, **options)
      described_class.new(name: :errors, max_rate: 0.05, counts: ->(_stage) { counts }, **options)
    end

    it "trips above the ceiling, once it has min_trials" do
      expect(guard({ trials: 100, events: 6 }).check(stage)).to have_attributes(status: :trip, sequential: false,
                                                                                counts: { trials: 100, events: 6 })
      expect(guard({ trials: 100, events: 5 }).check(stage)).to be_pass
      expect(guard({ "trials" => 9, "events" => 9 }, min_trials: 10).check(stage)).to have_attributes(status: :thin, detail: "9 of 10 trials")
    end

    it "raises on counts that aren't counts" do
      expect { guard(nil).check(stage) }.to raise_error(StandardFlags::Error, /must return \{ trials:, events: \}/)
      expect { guard({ trials: 1, events: 2 }).check(stage) }.to raise_error(StandardFlags::Error, /more events than trials/)
      expect { guard({ trials: -1, events: 0 }).check(stage) }.to raise_error(StandardFlags::Error, /non-negative Integer/)
    end
  end

  describe StandardFlags::Plans::Verdict do
    it "knows its statuses" do
      expect { described_class.new(guard: :x, status: :maybe) }.to raise_error(ArgumentError)
      expect(described_class.new(guard: "x", status: :srm)).to have_attributes(srm?: true, guard: :x)
      expect(described_class.new(guard: :x, status: :pass).to_h).to eq(guard: :x, status: :pass, sequential: false)
    end
  end

  describe "plan_target" do
    it "is declared once, never as :flag, with a find: callable" do
      expect(StandardFlags.define { plan_target :rollout, find: ->(id) { id } }.plan_targets[:rollout].find.call("7")).to eq("7")
      expect { StandardFlags.define { plan_target :flag, find: ->(id) { id } } }.to raise_error(StandardFlags::DefinitionError, /built in/)
      expect { StandardFlags.define { plan_target :rollout, find: 3 } }.to raise_error(StandardFlags::DefinitionError)
      expect { StandardFlags.define { plan_target :"bad name", find: ->(id) { id } } }.to raise_error(StandardFlags::DefinitionError)
      expect do
        StandardFlags.define do
          plan_target :rollout, find: ->(id) { id }
          plan_target :rollout, find: ->(id) { id }
        end
      end.to raise_error(StandardFlags::DefinitionError, /declared twice/)
    end

    it "can't take a name config.authorize already reads a meaning into" do
      expect { StandardFlags.define { plan_target :cohort, find: ->(id) { id } } }.to raise_error(StandardFlags::DefinitionError, /reserved/)
      expect { StandardFlags.define { plan_target :plan, find: ->(id) { id } } }.to raise_error(StandardFlags::DefinitionError, /reserved/)
    end

    it "is what target: names" do
      expect(declare(stages: [ 100 ], bake: 60, target: :rollout).target).to eq(:rollout)
      expect(declare(stages: [ 100 ], bake: 60, target: "flag").target).to eq(:flag)
    end
  end

  it "refuses a plan declared twice, and keeps plans through with_unit_key" do
    expect do
      StandardFlags.define do
        plan :ramp, stages: [ 100 ], bake: 60
        plan :ramp, stages: [ 100 ], bake: 60
      end
    end.to raise_error(StandardFlags::DefinitionError, /declared twice/)
    registry = StandardFlags.define do
      unit :account, from: ->(ctx) { ctx.account }
      flag :beta, owner: "growth", remove_by: "2099-01-01", final: true, unit: :account
      static_rule :beta, status: :running, percentage_bps: 100
      plan :ramp, stages: [ 100 ], bake: 60
    end
    expect(registry.with_unit_key(:account, "1").plan(:ramp)).to equal(registry.plan(:ramp))
    expect(registry.static_rule(:beta)).not_to be_nil
  end
end
