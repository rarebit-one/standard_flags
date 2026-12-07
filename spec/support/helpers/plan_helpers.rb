require_relative "operation_helpers"
require "active_support/testing/time_helpers"

# Shared pieces for the rollout plan specs.
module PlanHelpers
  # What the plan templates' sample and guard lambdas read; each example
  # sets it.
  METRICS = {}
  # The app records the :rollout plan target finds, by id.
  ROLLOUTS = {}

  # An app record a plan can drive: a staged rollout of something the gem
  # knows nothing about (a firmware rollout, say).
  class Rollout
    attr_reader :id, :bps, :calls
    attr_accessor :population, :fail_apply

    def initialize(id, bps: 0, population: 0)
      @id = id
      @bps = bps
      @population = population
      @calls = []
      @halted = false
    end

    def current_bps = @bps
    def salt = "rollout-#{id}"
    def halted? = @halted

    def apply_bps!(bps, actor:)
      raise IOError, "device ledger offline" if fail_apply

      @bps = bps
      @halted = false
      calls << [ :apply, bps, actor.to_s ]
    end

    def halt!(actor:)
      @halted = true
      calls << [ :halt, actor.to_s ]
    end
  end

  ERROR_RATE = { name: :error_rate, test: :threshold, max_rate: 0.05, min_trials: 20, counts: lambda { |_stage|
    PlanHelpers::METRICS[:hook]&.call
    PlanHelpers::METRICS.fetch(:counts)
  } }.freeze

  REGISTRY = proc do
    instance_eval(&OperationHelpers::REGISTRY)
    plan_target :rollout, find: ->(id) { PlanHelpers::ROLLOUTS[id] }
    plan :careful, stages: [ 100, 1_000, 5_000, 10_000 ], bake: 3_600, min_sample: 50,
                   sample: ->(_stage) { PlanHelpers::METRICS[:sample] }, guards: [ PlanHelpers::ERROR_RATE ]
    plan :quick, stages: [ 500, 10_000 ], bake: 600
    plan :canary, target: :rollout, stages: [ 100, 1_000, 10_000 ], bake: 3_600, min_sample: 10,
                  guards: [ PlanHelpers::ERROR_RATE ], on_halt: { thin: :pause }
  end

  # A flag that logs exposures (and one that doesn't), for the split check.
  SPLIT_REGISTRY = proc do
    unit :account, from: ->(ctx) { ctx.account }
    flag :logged_checkout, owner: "payments", remove_by: "2099-01-01", final: true, unit: :account, log_exposure: true
    flag :legacy_logged, owner: "payments", remove_by: "2099-01-01", final: true, unit: :account, log_exposure: true,
                         bucketing: { version: 1, salt: "legacy-logged" }
    flag :quiet_checkout, owner: "payments", remove_by: "2099-01-01", final: true, unit: :account
    plan :wide, stages: [ 1_000, 5_000, 10_000 ], bake: 3_600
    plan :ramp, stages: [ 100, 1_000, 5_000, 10_000 ], bake: 3_600
    plan :unchecked, stages: [ 1_000, 5_000, 10_000 ], bake: 3_600, srm: false
  end

  def self.reset!
    METRICS.replace(sample: 0, counts: { trials: 0, events: 0 })
    ROLLOUTS.clear
  end

  def plan_ops
    StandardFlags::Operations
  end

  def tick_actor
    StandardFlags::Plans::TICK_ACTOR
  end

  def tick!
    StandardFlags::Plans.tick!
  end

  def actions(result)
    result[:runs].map { |run| run[:action] }
  end

  def current_run(id)
    StandardFlags::Plans.store.run(id)
  end

  def healthy!(sample: 500, trials: 400, events: 4)
    METRICS.replace(sample: sample, counts: { trials: trials, events: events })
  end

  # One plan's life, step by step, on :careful (1% → 10% → 50% → 100%,
  # an hour's bake, 50 units, a 5% error ceiling) over :new_checkout. Each
  # step runs after the ones before it; `@run_id` is the run and `@outcome`
  # the last tick's result.
  def walk_steps
    {
      started: -> { @run_id = plan_ops::StartPlan.call(:careful, target: :new_checkout, actor: system_actor, reason: "spec").value[:run][:id] },
      # Half an hour in, with good numbers: still baking.
      baking: -> { healthy!.then { walk(30 * 60) } },
      # Baked, but only 10 of 50 units: it waits.
      thin: -> { METRICS.store(:sample, 10).then { walk(31 * 60) } },
      # Still thin past twice its bake: it holds.
      held: -> { walk(60 * 60) },
      # Hours later, with good numbers: a halted plan stays halted.
      still_held: -> { healthy!.then { walk(5 * 3_600) } },
      resumed: -> { plan_ops::ResumePlan.call(@run_id, actor: system_actor, reason: "spec") },
      # Its bake started again on resume; an hour on, it advances to 10%.
      advanced: -> { walk(61 * 60) },
      # Ten minutes into the new stage, a guard trips: harm pauses.
      tripped: -> { METRICS.store(:counts, { trials: 100, events: 20 }).then { walk(10 * 60) } },
      resumed_again: -> { healthy!.then { plan_ops::ResumePlan.call(@run_id, actor: system_actor, reason: "spec") } },
      # 50%, 100%, then complete, an hour apart.
      completed: -> { 3.times { walk(61 * 60) } }
    }
  end

  # The walk's run id, and the last tick's result.
  def walk_run_id = @run_id
  def last_tick = @outcome

  # Moves the clock on, then ticks.
  def walk(seconds)
    travel(seconds)
    @outcome = tick!
  end

  def walk_to(step)
    walk_steps.each do |name, action|
      instance_exec(&action)
      break if name == step
    end
  end

  # A stand-in for standard_audit's Operation contract whose rows land in
  # `audit_rows` ([event, metadata]).
  def install_audit_rows
    rows = audit_rows
    config = Struct.new(:enabled, :subscriptions, :raise_on_audit_write_error).new(true, [], true)
    operation = Module.new do
      def self.included(base)
        base.extend(Module.new { def audits(*) = nil })
      end

      private

      define_method(:audit!) { |action, actor: nil, metadata: {}, **| rows << [ action, metadata ] } # rubocop:disable Lint/UnusedBlockArgument
    end
    operation.const_set(:DeclarationError, Class.new(StandardError))
    audit = Module.new { define_singleton_method(:config) { config } }
    audit.const_set(:Operation, operation)
    stub_const("StandardAudit", audit)
  end
end

# Examples tagged :plans get these helpers and ActiveSupport's time travel,
# with the metrics and records reset before and the clock restored after.
RSpec.configure do |config|
  config.include PlanHelpers, :plans
  config.include ActiveSupport::Testing::TimeHelpers, :plans
  config.before(:each, :plans) { PlanHelpers.reset! }
  config.after(:each, :plans) { travel_back }
end
