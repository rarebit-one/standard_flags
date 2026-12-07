module StandardFlags
  module Plans
    # One pass over every running plan, as the system actor `plan_tick`.
    # For each run, outside any transaction:
    #
    # 1. The target must be on the run's stage. If a person paused, stopped
    #    or ramped it outside the plan, the plan holds (cause :drift), with
    #    what was observed in the evidence, and alerts: a plan never undoes
    #    a person's change.
    # 2. Every guard is checked, whatever the stage's age, and for a flag
    #    that logs exposures the SplitCheck too: a :trip halts for harm and
    #    an :srm for a split mismatch, at once.
    # 3. Before the stage has baked (the run's `bake_seconds`), nothing else
    #    happens.
    # 4. The sample (`sample:`, else the target's population) must reach the
    #    run's `min_sample`, and no guard may be :thin or failing. Otherwise
    #    the stage waits, and once it has had twice its bake it halts for a
    #    thin sample (a hold, by default) and alerts.
    # 5. Then AdvancePlan moves it on (or completes it after the last stage).
    #
    # Each transition is an operation pinned to the revision the decision
    # read, so a person's change in between wins: the run's lock_version,
    # and (through FlagTarget) the flag rule's as AdvancePlan's drift check
    # read it. A target changed under AdvancePlan holds the plan here. A run whose plan is no
    # longer declared, or whose target can't be found, is skipped. Every
    # failure (those, a refused transition, anything unexpected) is reported
    # once per run and kind in each process, and kept in the run's
    # `last_error` until the tick gets past it.
    #
    # Heartbeat: after looking at a run the tick sets `last_checked_at` (and
    # `last_error`), without touching lock_version, when either changed
    # meaning: the error is new or cleared, or the last write is older than
    # HEARTBEAT seconds. PlanHealthCheck warns on a running run whose
    # heartbeat is stale or that has an error.
    #
    # @api private
    class Tick
      HEARTBEAT = 4 * 60

      Outcome = Data.define(:run_id, :plan, :target, :action, :detail) do
        def to_h = { run_id: run_id, plan: plan, target: target, action: action, detail: detail }
        def error? = action == :error
      end

      def initialize(registry:, actor:)
        @registry = registry
        @actor = actor
      end

      def call
        Plans.store.runs(statuses: [ "running" ], limit: 10_000).reverse.map do |run|
          tick(run).tap { |outcome| heartbeat(run, outcome) }
        end
      end

      private

      attr_reader :registry, :actor

      def tick(run)
        template = registry.plan(run.plan)
        return failed(run, :not_declared, "plan :#{run.plan} is not declared") unless template

        target = Plans.resolve_target(run.target_type, run.target_key, registry: registry)
        stage = Stage.new(run_id: run.id, plan: template, target: target, index: run.stage_index, bps: run.stage_bps,
                          started_at: run.stage_started_at)
        decide(run, template, stage)
      rescue Operations::Failure => e
        failed(run, e.code, e.message)
      rescue StandardError => e
        failed(run, :error, e.class.name, report: "plan tick for run #{run.id} failed: #{e.class}")
      end

      def decide(run, template, stage)
        if (observed = stage.target.drift(run.stage_bps))
          return halt(run, :drift, :hold, Plans.drift_message(run, stage.target, observed), { observed: observed })
        end

        guards = template.guards
        skipped = SplitCheck.skip_reason(template, run, registry)
        guards += [ SplitCheck.new(run) ] unless skipped
        verdicts = guards.map { |guard| check(guard, stage) }
        evidence = { verdicts: verdicts.map(&:to_h), split_check: skipped }.compact
        if (tripped = verdicts.find(&:trip?))
          return halt(run, :harm, template.halt_action(:harm), "guard :#{tripped.guard} tripped: #{tripped.detail}", evidence)
        end
        if (mismatch = verdicts.find(&:srm?))
          return halt(run, :srm, template.halt_action(:srm),
                      "guard :#{mismatch.guard} found a sample ratio mismatch: #{mismatch.detail}", evidence)
        end

        gate(run, template, stage, verdicts, evidence)
      end

      def gate(run, template, stage, verdicts, evidence)
        elapsed = stage.elapsed
        return outcome(run, :baking, "#{elapsed.floor}s of #{run.bake_seconds.floor}s") if elapsed < run.bake_seconds

        sample = sample_for(run, template, stage)
        evidence[:sample] = sample
        short = thin_reasons(run, sample, verdicts)
        return advance(run, evidence) if short.empty?

        detail = short.join("; ")
        return outcome(run, :thin, detail) if elapsed < 2 * run.bake_seconds

        halt(run, :thin, template.halt_action(:thin), "stage #{run.stage_index + 1} (#{Plans.percent(run.stage_bps)}) is " \
                                                      "still thin after twice its bake: #{detail}", evidence)
      end

      def thin_reasons(run, sample, verdicts)
        reasons = []
        if run.min_sample && (sample.nil? || sample < run.min_sample)
          reasons << "#{sample.nil? ? 'no sample' : "#{sample} units"} of #{run.min_sample}"
        end
        verdicts.each do |verdict|
          reasons << "guard :#{verdict.guard} #{verdict.error? ? 'failed' : 'is thin'} (#{verdict.detail})" if verdict.thin? || verdict.error?
        end
        reasons
      end

      def check(guard, stage)
        verdict = guard.check(stage)
        raise Error, "guard :#{guard.name} returned #{verdict.class}, not a Plans::Verdict" unless verdict.is_a?(Verdict)

        verdict
      rescue StandardError => e
        Reporting.once(:plan_guard, stage.plan.name, guard.name, e.class.name) do
          Reporting.report(Error.new("plan :#{stage.plan.name} guard :#{guard.name} failed: #{e.class}"),
                           plan: stage.plan.name.to_s, guard: guard.name.to_s)
        end
        Verdict.new(guard: guard.name, status: :error, detail: e.class.name)
      end

      # A count, or nil when there is no source (or it failed, reported).
      def sample_for(run, template, stage)
        return nil unless run.min_sample

        raw = template.sample ? template.sample.call(stage) : stage.target.population
        raw.nil? ? nil : Plans.count!(raw, "plan :#{template.name} sample")
      rescue StandardError => e
        Reporting.once(:plan_sample, template.name, e.class.name) do
          Reporting.report(Error.new("plan :#{template.name} sample failed: #{e.class}"), plan: template.name.to_s)
        end
        nil
      end

      def advance(run, evidence)
        result = Operations::AdvancePlan.call(run.id, actor: actor, reason: "stage baked, sampled and guarded",
                                                      expected_revision: run.lock_version, registry: registry,
                                                      evidence: evidence)
        return drifted(run, result) if result.code == :target_drift

        transition(run, result) { result.value[:completed] ? :completed : :advanced }
      end

      # AdvancePlan found the target changed after step 1 looked (or while it
      # moved it), and rolled back. Off its stage now, the plan holds, as
      # step 1 would have; a change that left it on its stage (a description,
      # say) is no drift, and the next tick takes it up again.
      def drifted(run, result)
        target = Plans.resolve_target(run.target_type, run.target_key, registry: registry)
        observed = target.drift(run.stage_bps)
        return outcome(run, :stale, "target_drift: #{result.errors.join('; ')}") unless observed

        halt(run, :drift, :hold, Plans.drift_message(run, target, observed), { observed: observed })
      end

      def halt(run, cause, action, reason, evidence)
        result = Operations::HaltPlan.call(run.id, actor: actor, reason: reason, expected_revision: run.lock_version,
                                                   registry: registry, cause: cause, action: action, evidence: evidence)
        transition(run, result) { :halted }
      end

      # Losing to a person's change (:stale_revision) is not a failure.
      def transition(run, result)
        return outcome(run, yield, result.value[:run][:status]) if result.success?
        return outcome(run, :stale, "#{result.code}: #{result.errors.join('; ')}") if result.code == :stale_revision

        failed(run, result.code, "#{result.code}: #{result.errors.join('; ')}",
               report: "plan :#{run.plan} on #{run.target_label} could not move on (#{result.code}: #{result.errors.join('; ')})")
      end

      def failed(run, code, detail, report: "plan :#{run.plan} on #{run.target_label} is stuck (#{detail})")
        Reporting.once(:plan_tick_failed, run.id, code) do
          Reporting.report(Error.new(report), plan: run.plan, run_id: run.id, code: code.to_s)
        end
        outcome(run, :error, detail)
      end

      def heartbeat(run, outcome)
        error = outcome.error? ? outcome.detail : nil
        now = Plans.now
        return if run.last_error == error && run.last_checked_at && now - run.last_checked_at < HEARTBEAT

        Plans.store.touch_run(run.id, last_checked_at: now, last_error: error)
      rescue StandardError => e
        Reporting.once(:plan_heartbeat, e.class.name) do
          Reporting.report(Error.new("plan tick could not record its heartbeat (#{e.class})"))
        end
      end

      def outcome(run, action, detail)
        Outcome.new(run_id: run.id, plan: run.plan, target: run.target_label, action: action, detail: detail)
      end
    end
  end
end
