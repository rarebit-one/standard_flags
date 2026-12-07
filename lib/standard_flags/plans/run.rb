module StandardFlags
  module Plans
    # One plan instance: a template driving one target, stored in
    # standard_flags_plan_runs. Statuses:
    #
    # * running    — the tick advances it as each stage passes;
    # * halted     — stopped by a guard, a thin sample, a drifted target or a
    #                person, with `halt_action` (pause or hold), `halt_cause`
    #                (harm, thin, srm, drift or manual) and `halt_reason`;
    #                only ResumePlan moves it on;
    # * completed  — its last stage passed;
    # * superseded — halted, then replaced by a new StartPlan on its target;
    # * cancelled  — stopped for good by CancelPlan, the target left as it was.
    #
    # At most one run per target is running or halted. `stages`,
    # `bake_seconds` and `min_sample` are the template's as they were at
    # StartPlan: editing the template later changes new runs only.
    # `last_checked_at` and `last_error` are the tick's (see Tick).
    RUN_STATUSES = %w[running halted completed superseded cancelled].freeze
    ACTIVE_STATUSES = %w[running halted].freeze

    Run = Data.define(:id, :plan, :target_type, :target_key, :status, :stages, :bake_seconds, :min_sample,
                      :stage_index, :stage_bps, :stage_started_at, :halt_action, :halt_cause, :halt_reason,
                      :halted_at, :completed_at, :cancelled_at, :started_by, :last_checked_at, :last_error,
                      :lock_version, :created_at) do
      def self.build(**attributes)
        values = members.to_h { |name| [ name, attributes[name] ] }
        new(**values.merge(id: attributes[:id]&.to_s, stages: Array(attributes[:stages]).map(&:to_i).freeze,
                           bake_seconds: attributes[:bake_seconds]&.to_f))
      end

      def running? = status == "running"
      def halted? = status == "halted"
      def active? = ACTIVE_STATUSES.include?(status)

      def flag? = target_type == FLAG_TARGET.to_s

      def final_stage? = stage_index == stages.size - 1

      # "flag:new_checkout", "firmware_rollout:42".
      def target_label
        "#{target_type}:#{target_key}"
      end

      # What audit rows keep, before and after a transition.
      def audit_state
        { status: status, stage_index: stage_index, stage_bps: stage_bps, stage_started_at: time(stage_started_at),
          halt_action: halt_action, halt_cause: halt_cause, halt_reason: halt_reason, halted_at: time(halted_at),
          completed_at: time(completed_at), cancelled_at: time(cancelled_at) }
      end

      def to_h
        { id: id, plan: plan, target: { type: target_type, key: target_key }, stages: stages, bake_seconds: bake_seconds,
          min_sample: min_sample, started_by: started_by, revision: lock_version, created_at: time(created_at),
          last_checked_at: time(last_checked_at), last_error: last_error, **audit_state }
      end

      private

      def time(value)
        value&.utc&.iso8601(6)
      end
    end
  end
end
