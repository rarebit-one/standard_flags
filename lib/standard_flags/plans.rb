require "standard_flags/plans/sequential"
require "standard_flags/plans/guards"
require "standard_flags/plans/template"
require "standard_flags/plans/run"
require "standard_flags/plans/targets"
require "standard_flags/plans/store"
require "standard_flags/plans/split_check"
require "standard_flags/plans/tick"

module StandardFlags
  # Staged rollout plans. A template in config/flags.rb says how to ramp
  # (Template); a run in standard_flags_plan_runs ramps one target through
  # it (Run): a flag's runtime rule, or an app record through a
  # `plan_target`.
  #
  #   StandardFlags.define do
  #     plan :careful_ramp, stages: [ 100, 1_000, 5_000, 10_000 ], bake: 24.hours, min_sample: 200,
  #                         sample: ->(stage) { Checkout.sessions(since: stage.started_at) },
  #                         guards: [ { name: :error_rate, max_rate: 0.02, min_trials: 100,
  #                                     counts: ->(stage) { Checkout.error_counts(since: stage.started_at) } } ]
  #   end
  #
  #   ops = StandardFlags::Operations
  #   ops::StartPlan.call(:careful_ramp, target: :new_checkout, actor: current_user, reason: "ship it")
  #
  # The app schedules StandardFlags::PlanTickJob (every 5 minutes, say);
  # each tick advances the plans whose stage has baked, reached its sample
  # and passed its guards, and halts the ones a guard trips or that stay thin
  # for twice their bake. Every transition goes through an audited operation
  # (StartPlan, AdvancePlan, HaltPlan, ResumePlan); a halt also reports
  # through `config.error_reporter` / Rails.error and publishes
  # `plan_halted.standard_flags`. A halted plan never resumes by itself.
  module Plans
    FLAG_TARGET = :flag
    # Seconds without a tick before a running plan is reported stale: six
    # ticks at the suggested 5 minutes.
    STALE_AFTER = 30 * 60
    # Who the tick acts as.
    TICK_ACTOR = Actor.system("plan_tick")

    # Raised (and reported, never thrown) when a plan halts by itself.
    class Halted < StandardFlags::Error; end

    # Fiber-local: the ids of the runs the current plan operation drives.
    DRIVING = :standard_flags_plan_driving

    autoload :ActiveRecordStore, "standard_flags/plans/active_record_store"
    autoload :PlanRunRecord, "standard_flags/plans/active_record_store"

    class << self
      # `config.plan_store`, else the ActiveRecord store when runtime rules
      # live in a Runtime::ActiveRecordStore, else a MemoryStore (one per
      # runtime store: a Runtime::MemoryStore or an app's own).
      def store
        StandardFlags.config.plan_store || default_store
      end

      # Ticks skipped in a row (another tick holding the lock) before it is
      # reported, and then every SKIP_REPEAT more.
      SKIPS_REPORTED = 3
      SKIP_REPEAT = 12

      # Runs one tick, single-flight: when another tick holds the lock it
      # returns `{ skipped: true, runs: [] }` at once. Otherwise
      # `{ skipped: false, runs: [Outcome#to_h, ...] }`, one per running plan.
      # Publishes `plan_tick.standard_flags` with the counts per action.
      # SKIPS_REPORTED skips in a row in one process are reported: a lock
      # that is never given back stops every plan.
      def tick!(registry: StandardFlags.registry, actor: TICK_ACTOR)
        outcomes = store.single_flight { Tick.new(registry: registry, actor: actor).call }
        skipped = outcomes == :busy
        count_skip(skipped)
        runs = skipped ? [] : outcomes.map(&:to_h)
        Reporting.instrument(:plan_tick, skipped: skipped, actions: runs.map { |run| run[:action] }.tally)
        { skipped: skipped, runs: runs }
      end

      # One line per run needing a person: halted, or running with an error
      # from the tick, or running without a tick for `stale_after` seconds
      # (is the tick scheduled?). For PlanHealthCheck and, when plans are
      # declared, HealthCheck.
      def health_warnings(stale_after: STALE_AFTER, limit: 50)
        now = self.now
        store.runs(statuses: ACTIVE_STATUSES, limit: limit).filter_map do |run|
          if run.halted?
            "plan :#{run.plan} on #{run.target_label} is halted (#{run.halt_action}, #{run.halt_cause}) since " \
              "#{run.halted_at&.utc&.iso8601}: #{run.halt_reason}"
          elsif run.last_error
            "plan :#{run.plan} on #{run.target_label} is stuck: #{run.last_error}"
          elsif now - (run.last_checked_at || run.created_at) > stale_after
            "plan :#{run.plan} on #{run.target_label} has not been ticked since " \
              "#{(run.last_checked_at || run.created_at).utc.iso8601}; is StandardFlags::PlanTickJob scheduled?"
          end
        end
      rescue StandardError => e
        [ "plan runs could not be read (#{(e.cause_class if e.is_a?(Runtime::StoreError)) || e.class})" ]
      end

      # "flag:new_checkout is paused at 10%, not running at 10% (stage 2)".
      def drift_message(run, target, observed)
        seen = observed.key?(:current_bps) ? "serves #{percent(observed[:current_bps])}" : flag_state(observed)
        "#{target.label} #{seen}, not #{run.flag? ? 'running at ' : ''}#{percent(run.stage_bps)} " \
          "(stage #{run.stage_index + 1}); it was changed outside the plan"
      end

      # Keys of the flags a running or halted plan targets, which exposure
      # purges spare. Empty, without a query, when the plan runs table isn't
      # there; raises when it can't be read.
      def active_flag_keys(registry: StandardFlags.registry)
        active_flag_runs(registry: registry).to_set { |run| run.target_key.to_sym }
      end

      # The running or halted run on flag `key`, which a fresh Restart must
      # not re-salt; nil, without a query, when the plan runs table isn't
      # there. Raises when it can't be read.
      def active_flag_run(key, registry: StandardFlags.registry)
        active_flag_runs(registry: registry).find { |run| run.target_key == key.to_s }
      end

      # Refuses (:plan_active) `what` ("a start") setting flag `key`'s `rule`
      # running while a halted plan targets it: a halted plan checks no
      # guards, so the flag would serve its rollout with nothing watching
      # while the plan still claims it. The way back is ResumePlan (guards
      # on, a fresh bake) or CancelPlan. The plan's own operations pass, by
      # the run they drive (ResumePlan starts its paused flag), whoever the
      # actor is. A running plan's target may start: its tick still checks
      # it. Raises when the runs can't be read.
      def halted_guard!(key, rule, what, registry: StandardFlags.registry)
        run = active_flag_run(key, registry: registry)
        return unless run&.halted? && !driving?(run)

        resume = rule.paused? ? "resume the plan (ResumePlan), which restarts the flag with its guards checked, or " : ""
        raise Operations::Failure.new(:plan_active, "plan :#{run.plan} (run #{run.id}) is halted on #{run.target_label} and " \
                                                    "checks no guards while halted, so #{what} would serve its rollout " \
                                                    "unwatched; #{resume}cancel the plan (CancelPlan) first")
      end

      # Runs the block as a plan operation; the runs it drives (drive!) pass
      # halted_guard!.
      def driving
        outer = Thread.current[DRIVING]
        Thread.current[DRIVING] = Set.new
        yield
      ensure
        Thread.current[DRIVING] = outer
      end

      def drive!(run)
        Thread.current[DRIVING]&.add(run.id.to_s)
        run
      end

      def driving?(run)
        Thread.current[DRIVING]&.include?(run.id.to_s) || false
      end

      # The target a run (or StartPlan) names: `:flag` and a flag key, or a
      # declared `plan_target` and a record key. Raises
      # Operations::Failure when it can't be found.
      def resolve_target(type, key, registry: StandardFlags.registry)
        type = type.to_s.to_sym
        return flag_target(key, registry) if type == FLAG_TARGET

        declared = registry.plan_targets[type]
        raise Operations::Failure.new(:unknown_target, "unknown plan target type :#{type}") unless declared

        record = declared.find.call(key)
        raise Operations::Failure.new(:unknown_target, "#{type}:#{key} was not found") if record.nil?

        RecordTarget.new(type, key, record)
      end

      def now
        Time.now.utc
      end

      # Running and halted flag runs. An app that declares no plan and sets
      # no `config.plan_store` has none, so no store is touched (nor
      # ActiveRecord loaded): a custom runtime store works as it did before
      # plans.
      def active_flag_runs(registry: StandardFlags.registry)
        return [] if StandardFlags.config.plan_store.nil? && registry.plans.empty?

        current = store
        return [] unless current.ready?

        current.runs(statuses: ACTIVE_STATUSES, limit: 100_000).select(&:flag?)
      end

      # `value` as a non-negative Integer count, or raises.
      def count!(value, what)
        return value if value.is_a?(Integer) && value >= 0

        raise Error, "#{what} must be a non-negative Integer, not #{value.class}"
      end

      # `{ trials:, events: }` with 0 <= events <= trials, or raises.
      def counts!(value, what)
        raise Error, "#{what} must return { trials:, events: }, not #{value.class}" unless value.is_a?(Hash)

        hash = value.transform_keys(&:to_sym)
        trials = count!(hash[:trials], "#{what} trials")
        events = count!(hash[:events], "#{what} events")
        raise Error, "#{what} counted more events than trials" if events > trials

        { trials: trials, events: events }
      end

      def percent(bps)
        format("%g%%", bps / 100.0)
      end

      private

      def flag_state(observed)
        return "has no runtime rule" if observed[:status] == "none"
        return "serves #{observed[:fallthrough_value]} to every unit through its fallthrough value" if observed.key?(:fallthrough_value)

        "is #{observed[:status]} at #{percent(observed[:percentage_bps] || 0)}"
      end

      def count_skip(skipped)
        @skips = skipped ? (@skips || 0) + 1 : 0
        return unless @skips >= SKIPS_REPORTED && ((@skips - SKIPS_REPORTED) % SKIP_REPEAT).zero?

        Reporting.report(Error.new("plan tick skipped #{@skips} times in a row: another tick holds the lock"))
      end

      def flag_target(key, registry)
        key = key.to_s.to_sym
        if registry.tombstoned?(key)
          raise Operations::Failure.new(:tombstoned_flag, "flag :#{key} was removed on #{registry.tombstones[key].removed.iso8601}")
        end
        raise Operations::Failure.new(:unknown_flag, "unknown flag :#{key}") unless registry.key?(key)

        FlagTarget.new(key, registry: registry)
      end

      def default_store
        runtime = Runtime.store
        return ActiveRecordStore.new if active_record?(runtime)

        @memory = nil unless @memory_for.equal?(runtime)
        @memory_for = runtime
        @memory ||= MemoryStore.new
      end

      # Without loading Runtime::ActiveRecordStore (and so ActiveRecord) when
      # nothing has used it.
      def active_record?(runtime)
        !Runtime.autoload?(:ActiveRecordStore) && runtime.is_a?(Runtime::ActiveRecordStore)
      end
    end
  end
end
