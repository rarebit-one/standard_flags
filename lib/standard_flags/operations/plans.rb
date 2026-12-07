module StandardFlags
  module Operations
    # The steps every plan operation takes, in order:
    #
    # 1. Resolve the actor and require a reason, as Base does.
    # 2. Authorise "flags:ramp" on "plan:<name>", and on the target: the flag
    #    key for a flag (the flag operations a plan drives check it again),
    #    or "<type>:<key>" for an app record, so a policy can limit which
    #    records a person may drive.
    # 3. In one plan-store write: lock the run (StartPlan: supersede a halted
    #    run on the target, refuse a running one), check `expected_revision`
    #    against its lock_version (:stale_revision), drive the target, save
    #    the run, and write the audit row (`standard_flags.plan.*`).
    # 4. Once committed, each step on its own so one failing can't stop the
    #    next: HaltPlan publishes `plan_halted.standard_flags` and, for a
    #    halt nobody asked for or a refused pause, reports a Plans::Halted
    #    through `config.error_reporter` / Rails.error; then the event is
    #    published.
    #
    # Results carry `value: { run:, plan:, target:, revision: }` plus what
    # the operation adds. Failures are Results, never exceptions.
    class PlanOperation
      SCOPE = "flags:ramp".freeze

      class << self
        def call(target, actor: nil, reason: nil, expected_revision: nil, registry: StandardFlags.registry, **args)
          new(target, actor: actor, reason: reason, expected_revision: expected_revision, registry: registry, args: args).call
        end

        def arguments(required: [], optional: [])
          @required = required.freeze
          @optional = optional.freeze
        end

        def required_arguments = @required || []
        def optional_arguments = @optional || []

        def operation_name
          name.split("::").last.gsub(/([a-z])([A-Z])/, '\1_\2').downcase
        end
      end

      attr_reader :actor, :reason, :registry, :args

      def initialize(target, actor:, reason:, expected_revision:, registry:, args:)
        @target = target
        @given_actor = actor
        @reason = reason
        @expected_revision = expected_revision
        @registry = registry
        @args = args
      end

      def call
        @actor = resolve_actor
        check_reason!
        check_arguments!
        prepare
        authorize!
        @announcements = []
        value = Plans.driving do
          Plans.store.write do |tx|
            @tx = tx
            perform.tap { tx.after_commit { committed } }
          end
        end
        Result.success(value)
      rescue Failure => e
        Result.failure(e.code, e.message)
      rescue Runtime::StoreError => e
        Reporting.report(e, operation: self.class.operation_name)
        Result.failure(:store_error, e.message)
      rescue StandardError => e
        raise if e.class.name == "StandardAudit::Operation::DeclarationError"

        Reporting.report(Error.new("#{self.class.operation_name} failed: #{e.class}"), operation: self.class.operation_name)
        Result.failure(:error, "#{self.class.operation_name} failed: #{e.class}")
      end

      private

      attr_reader :tx, :template

      def resolve_actor
        actor = @given_actor || StandardFlags.config.actor_resolver&.call
        return actor unless actor.nil?

        raise Failure.new(:actor_missing, "no actor: pass actor:, configure config.actor_resolver, " \
                                          "or use StandardFlags::Actor.system(...)")
      end

      def check_reason!
        return if @reason.is_a?(String) && !@reason.strip.empty?

        raise Failure.new(:invalid, "a reason is required")
      end

      def check_arguments!
        klass = self.class
        unknown = args.keys - klass.required_arguments - klass.optional_arguments
        missing = klass.required_arguments - args.keys
        raise Failure.new(:invalid, "unknown argument(s): #{unknown.join(', ')}") unless unknown.empty?
        raise Failure.new(:invalid, "missing argument(s): #{missing.join(', ')}") unless missing.empty?
        return if @expected_revision.nil? || @expected_revision.is_a?(Integer)

        raise Failure.new(:invalid, "expected_revision must be an Integer")
      end

      # Run operations read the run (unlocked) to learn its plan and target;
      # the write locks and re-reads it.
      def prepare
        run = Plans.store.run(@target)
        raise Failure.new(:unknown_run, "no plan run #{@target.inspect}") unless run

        @plan_name = run.plan.to_sym
        @target_ref = [ run.target_type.to_sym, run.target_key ]
      end

      def authorize!
        type, key = @target_ref
        target_key = type == Plans::FLAG_TARGET ? key.to_sym : "#{type}:#{key}"
        [ "plan:#{@plan_name}", target_key ].each do |name|
          allowed = begin
            StandardFlags.config.authorize.call(actor, SCOPE, name)
          rescue StandardError => e
            Reporting.report(e, operation: self.class.operation_name, plan: @plan_name.to_s)
            false
          end
          raise Failure.new(:unauthorized, "#{Actor.label(actor)} may not #{SCOPE} #{name.inspect}") unless allowed
        end
      end

      def lock_run!
        run = tx.lock_run(@target)
        raise Failure.new(:unknown_run, "no plan run #{@target.inspect}") unless run

        Plans.drive!(run)
        if !@expected_revision.nil? && @expected_revision != run.lock_version
          raise Failure.new(:stale_revision, "plan run #{run.id} is at revision #{run.lock_version}, not " \
                                             "#{@expected_revision}; reload and try again")
        end

        run
      end

      def template!(name)
        registry.plan(name) || raise(Failure.new(:unknown_plan, "plan :#{name} is not declared"))
      end

      def target_for(run)
        Plans.resolve_target(run.target_type, run.target_key, registry: registry)
      end

      def require_status!(run, *statuses)
        return if statuses.include?(run.status)

        raise Failure.new(:invalid, "plan run #{run.id} is #{run.status}; #{self.class.operation_name} needs it " \
                                    "#{statuses.join(' or ')}")
      end

      # Refuses to drive a target someone changed outside the plan.
      def check_drift!(run, target)
        observed = target.drift(run.stage_bps)
        raise Failure.new(:target_drift, Plans.drift_message(run, target, observed)) if observed
      end

      # The reason the target's own operations are given.
      def target_reason(run, what)
        "plan :#{run.plan} (run #{run.id}) #{what}: #{reason}"
      end

      # Records the transition inside the write and queues its event.
      def publish(verb, before, run, target, extra = {})
        event = Events::PLAN_EVENTS.fetch(verb)
        payload = { actor: actor.is_a?(Actor) ? nil : actor, actor_label: Actor.label(actor), reason: reason,
                    plan: run.plan, run_id: run.id, target: { type: run.target_type, key: run.target_key },
                    key: (run.target_key if run.flag?), salt: safe_salt(target), before: before,
                    after: run.audit_state, revision: run.lock_version, **extra }
        published = Audit.record(tx, event, payload)
        @announcements << -> { Audit.announce(event, payload, published: published) }
        { run: run.to_h, plan: run.plan, target: run.target_label, revision: run.lock_version, **extra.except(:evidence) }
      end

      def safe_salt(target)
        target&.salt
      rescue StandardError
        nil
      end

      def committed
        @announcements.each do |announcement|
          announcement.call
        rescue StandardError => e
          warn "[standard_flags] after-commit step of #{self.class.operation_name} failed: #{e.class}"
        end
      end

      def arg(name) = args[name]
    end

    # Starts plan `name` on a target: `target:` is a flag key (or
    # `{ type: :flag, key: }`), or `{ type: <plan_target>, key: <id> }`. The
    # target moves to the first stage (or `stage:`, an index) now. The run
    # keeps the template's stages, bake and min_sample as they are now, so
    # editing the template later changes new runs only. A plan never ramps a
    # target down, so it refuses a stage below what the target already
    # serves. A halted run on the same target is marked superseded in the
    # same write; a running one refuses (:plan_active).
    class StartPlan < PlanOperation
      arguments required: %i[target], optional: %i[stage]

      private

      def prepare
        @plan_name = @target.to_s.to_sym
        @template = template!(@plan_name)
        @target_ref = target_ref
      end

      def perform
        type, key = @target_ref
        target = Plans.resolve_target(type, key, registry: registry)
        check_template_target!(type)
        index = stage_index
        bps = template.stages[index]
        check_sample_source!(target)
        target.check_start!
        current = target.current_bps
        if current > bps
          raise Failure.new(:invalid, "#{target.label} already serves #{Plans.percent(current)}; a plan never ramps down, " \
                                      "so pass a stage: at or above it")
        end

        superseded = supersede!(type, key)
        run = tx.create_run(plan: @plan_name.to_s, target_type: type.to_s, target_key: key.to_s, status: "running",
                            stages: template.stages, bake_seconds: template.bake, min_sample: template.min_sample,
                            stage_index: index, stage_bps: bps, stage_started_at: Plans.now, started_by: Actor.label(actor))
        raise Failure.new(:plan_active, "#{target.label} already has a running plan") unless run

        target.apply_bps!(bps, actor: actor, reason: target_reason(run, "started at stage #{index + 1}"))
        publish(:started, nil, run, target, superseded: superseded&.id, stages: template.stages,
                                            bake_seconds: template.bake, min_sample: template.min_sample)
      end

      def target_ref
        ref = arg(:target)
        case ref
        when Hash
          ref = ref.transform_keys(&:to_sym)
          [ (ref[:type] || Plans::FLAG_TARGET).to_s.to_sym, ref[:key].to_s ]
        when String, Symbol then [ Plans::FLAG_TARGET, ref.to_s ]
        else raise Failure.new(:invalid, "target: must be a flag key or { type:, key: }")
        end.tap { |_type, key| raise Failure.new(:invalid, "target: needs a key") if key.strip.empty? }
      end

      def check_template_target!(type)
        return if template.target.nil? || template.target == type

        raise Failure.new(:invalid, "plan :#{@plan_name} targets :#{template.target}, not :#{type}")
      end

      def stage_index
        index = args.fetch(:stage, 0)
        return index if index.is_a?(Integer) && index.between?(0, template.stages.size - 1)

        raise Failure.new(:invalid, "stage: must be an index from 0 to #{template.stages.size - 1}")
      end

      def check_sample_source!(target)
        return if template.min_sample.nil? || template.sample || !target.is_a?(Plans::FlagTarget)

        raise Failure.new(:invalid, "plan :#{@plan_name} has min_sample: but no sample:, and a flag has no population to count")
      end

      def supersede!(type, key)
        existing = tx.active_run(type, key)
        return nil unless existing
        raise Failure.new(:plan_active, "#{existing.target_label} already has a running plan (run #{existing.id})") if existing.running?

        tx.save_run(existing, status: "superseded")
      end
    end

    # Moves a running plan to its next stage now, or completes it after the
    # last one (`completed: true`). The tick calls it once a stage has baked,
    # reached its sample and passed its guards, with what it saw as
    # `evidence:`; a person can call it to skip the wait. Either way it
    # refuses (:target_drift) a target that isn't on the run's stage: a
    # person paused, stopped or ramped it outside the plan, and a plan never
    # undoes that.
    class AdvancePlan < PlanOperation
      arguments optional: %i[evidence]

      private

      def perform
        run = lock_run!
        require_status!(run, "running")
        target = target_for(run)
        check_drift!(run, target)
        before = run.audit_state
        evidence = arg(:evidence)
        if run.final_stage?
          run = tx.save_run(run, status: "completed", completed_at: Plans.now)
          return publish(:completed, before, run, target, completed: true, evidence: evidence)
        end

        index = run.stage_index + 1
        bps = run.stages.fetch(index)
        target.apply_bps!(bps, actor: actor, reason: target_reason(run, "advanced to stage #{index + 1}"))
        run = tx.save_run(run, stage_index: index, stage_bps: bps, stage_started_at: Plans.now)
        publish(:advanced, before, run, target, completed: false, evidence: evidence)
      end
    end

    # Halts a running plan. `action: :pause` (the default) halts the target
    # (a flag's rule pauses and serves its code default; an app record's
    # `halt!` runs); `:hold` leaves it serving what it serves. `cause:` is
    # :manual (the default) or, from the tick, :harm, :thin, :srm or :drift.
    #
    # A pause the target refuses (a flag pinned by ENV, say) still halts the
    # plan, as a hold, with the refusal in `halt_reason` and the evidence
    # (`pause_refused:`), and is always reported: the plan must stop, and
    # someone must clear the refusal.
    #
    # `plan_halted.standard_flags` is published for every halt; a halt with
    # any cause but :manual, or a refused pause, is also reported as a
    # Plans::Halted. Only ResumePlan (or CancelPlan) moves it on.
    class HaltPlan < PlanOperation
      CAUSES = %i[manual harm thin srm drift].freeze

      arguments optional: %i[action cause evidence]

      private

      def perform
        action = (arg(:action) || :pause).to_s.to_sym
        cause = (arg(:cause) || :manual).to_s.to_sym
        raise Failure.new(:invalid, "action: must be pause or hold") unless Plans::Template::ACTIONS.include?(action)
        raise Failure.new(:invalid, "cause: must be one of #{CAUSES.join(', ')}") unless CAUSES.include?(cause)

        run = lock_run!
        require_status!(run, "running")
        target = target_for(run)
        before = run.audit_state
        refused = pause!(run, target, cause) if action == :pause
        action = :hold if refused
        halt_reason = refused ? "#{reason} (pause refused: #{refused})" : reason
        evidence = refused ? (arg(:evidence) || {}).merge(pause_refused: refused) : arg(:evidence)
        run = tx.save_run(run, status: "halted", halt_action: action.to_s, halt_cause: cause.to_s, halt_reason: halt_reason,
                               halted_at: Plans.now)
        value = publish(:halted, before, run, target, action: action, cause: cause, evidence: evidence)
        @announcements.unshift(-> { alert(run, action, cause, halt_reason, refused) })
        value
      end

      # The refusal, or nil once the target is halted. In a savepoint, so a
      # refusal (or an app record's halt! raising) leaves the write usable.
      def pause!(run, target, cause)
        tx.isolated { target.halt!(actor: actor, reason: target_reason(run, "halted (#{cause})")) }
        nil
      rescue Failure => e
        e.message
      rescue StandardError => e
        "#{target.label} halt! raised #{e.class}"
      end

      def alert(run, action, cause, halt_reason, refused)
        payload = { plan: run.plan, run_id: run.id, target: run.target_label, action: action, cause: cause,
                    reason: halt_reason, actor: Actor.label(actor) }
        Reporting.instrument(:plan_halted, payload)
        return if cause == :manual && !refused

        Reporting.report(Plans::Halted.new("plan :#{run.plan} on #{run.target_label} halted (#{action}, #{cause}): #{halt_reason}"),
                         plan: run.plan, run_id: run.id, target: run.target_label, cause: cause.to_s, action: action.to_s)
      end
    end

    # Resumes a halted plan at the stage it halted in, whose bake starts
    # again now. The target is put back on that stage when it was paused or
    # has drifted (a paused flag's rule is ramped as needed and started
    # again). A target serving more than the stage refuses (:target_drift):
    # a plan never ramps down; cancel the plan, or bring the target back
    # first. Refused while another run on the target is active, and for a
    # flag whose fallthrough serves the rollout value (as StartPlan is).
    class ResumePlan < PlanOperation
      arguments

      private

      def perform
        run = lock_run!
        require_status!(run, "halted")
        template!(run.plan)
        target = target_for(run)
        observed = target.drift(run.stage_bps)
        if observed && target.current_bps > run.stage_bps
          raise Failure.new(:target_drift, "#{Plans.drift_message(run, target, observed)}; a plan never ramps down, so " \
                                           "cancel it or bring the target back to the stage first")
        end
        target.check_start!

        before = run.audit_state
        if run.halt_action == "pause" || observed
          target.apply_bps!(run.stage_bps, actor: actor, reason: target_reason(run, "resumed at stage #{run.stage_index + 1}"))
        end
        run = tx.save_run(run, status: "running", halt_action: nil, halt_cause: nil, halt_reason: nil, halted_at: nil,
                               stage_started_at: Plans.now)
        publish(:resumed, before, run, target, halted: before.slice(:halt_action, :halt_cause, :halt_reason))
      end
    end

    # Ends a running or halted plan for good: the run is cancelled and the
    # target is left exactly as it is (to stop serving the rollout, halt the
    # plan with a pause first, or Pause the flag). The target is free for a
    # new plan at once.
    class CancelPlan < PlanOperation
      arguments

      private

      def perform
        run = lock_run!
        require_status!(run, "running", "halted")
        before = run.audit_state
        run = tx.save_run(run, status: "cancelled", cancelled_at: Plans.now)
        publish(:cancelled, before, run, salt_source(run))
      end

      # The target, for its salt in the audit row; a cancel never needs it,
      # so one that can't be found (a deleted record) is no reason to refuse.
      def salt_source(run)
        target_for(run)
      rescue StandardError
        nil
      end
    end
  end
end
