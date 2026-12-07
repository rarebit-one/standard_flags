module StandardFlags
  module MCP
    # The declared plan templates and their runs, for plans the actor may
    # read ("flags:read" on "plan:<name>"), newest runs first. With no plan
    # declared it answers empty lists without reading the store.
    class ListPlans < Tool
      STATUSES = Plans::RUN_STATUSES

      tool_name "list_plans"
      description "List rollout plan templates (stages, bake, min_sample, guards, on_halt) and their runs: " \
                  "target, status, current stage, halt reason and revision."
      schema({ status: { type: "string", enum: STATUSES, description: "Only runs with this status" },
               limit: { type: "integer", description: "At most this many runs (default 50, at most 500)" } })

      private

      def perform(args)
        templates = registry.plans.values.sort_by(&:name)
        return { plans: [], runs: [] } if templates.empty?

        readable = templates.select { |template| allowed?("flags:read", "plan:#{template.name}") }
        if readable.empty? && !templates.empty?
          raise ToolError.new(:unauthorized, "#{Actor.label(actor)} may not flags:read any plan")
        end

        { plans: readable.map(&:summary), runs: runs(args, readable.map { |template| template.name.to_s }) }
      end

      def runs(args, names)
        status = args["status"]
        raise ToolError.new(:invalid_arguments, "status must be one of #{STATUSES.join(', ')}") if status && !STATUSES.include?(status)

        limit = (args["limit"] || 50).clamp(1, 500)
        return [] if names.empty?

        Plans.store.runs(statuses: status && [ status ], plan: names, limit: limit).map(&:to_h)
      rescue Runtime::StoreError => e
        raise ToolError.new(:store_error, "could not read plan runs (#{e.cause_class || e.class})")
      end
    end

    # A tool that runs one plan operation; `reason` is required and
    # `expected_revision` (the run's revision from list_plans) optional.
    class PlanOperationTool < Tool
      RUN = {
        run_id: { type: "string", description: "The plan run's id (from list_plans)" },
        reason: { type: "string", description: "Why; written to the audit log" },
        expected_revision: { type: "integer", description: "Refuse unless the run is still at this revision (from list_plans)" }
      }.freeze

      class << self
        def operation(klass = nil)
          @operation = klass if klass
          @operation
        end
      end

      private

      def perform(args)
        result = self.class.operation.call(target(args), actor: actor, reason: args["reason"],
                                                         expected_revision: args["expected_revision"],
                                                         registry: registry, **operation_args(args))
        raise ToolError.new(result.code, result.errors.join("; ")) unless result.success?

        result.value
      end

      def target(args)
        args["run_id"]
      end

      def operation_args(_args)
        {}
      end
    end

    class StartPlan < PlanOperationTool
      tool_name "start_plan"
      description "Start a declared rollout plan on a target: a flag (target_type flag, the default) or an app " \
                  "record type the app declared. The target moves to the first stage now. Needs flags:ramp."
      operation Operations::StartPlan
      schema({ plan: { type: "string", description: "The plan template's name" },
               target_type: { type: "string", description: "flag (default) or a declared plan_target" },
               target_key: { type: "string", description: "The flag key, or the record's id" },
               stage: { type: "integer", description: "Start at this stage index instead of the first" },
               reason: RUN[:reason] },
             required: %w[plan target_key reason])

      private

      def target(args) = args["plan"]

      def operation_args(args)
        { target: { type: args["target_type"] || "flag", key: args["target_key"] } }.merge(args.key?("stage") ? { stage: args["stage"] } : {})
      end
    end

    class AdvancePlan < PlanOperationTool
      tool_name "advance_plan"
      description "Move a running plan to its next stage now, without waiting for the tick (completes it after " \
                  "the last stage). Needs flags:ramp."
      operation Operations::AdvancePlan
      schema(RUN, required: %w[run_id reason])
    end

    class HaltPlan < PlanOperationTool
      tool_name "halt_plan"
      description "Halt a running plan: action pause (the default) stops the target serving the rollout; hold " \
                  "keeps it where it is. Only resume_plan moves it on. Needs flags:ramp."
      operation Operations::HaltPlan
      schema(RUN.merge(action: { type: "string", enum: %w[pause hold], description: "pause (default) or hold" }),
             required: %w[run_id reason])

      private

      def operation_args(args) = args.key?("action") ? { action: args["action"] } : {}
    end

    class CancelPlan < PlanOperationTool
      tool_name "cancel_plan"
      description "End a running or halted plan for good, leaving its target exactly as it is (halt it with pause " \
                  "first to stop serving the rollout). Needs flags:ramp."
      operation Operations::CancelPlan
      schema(RUN, required: %w[run_id reason])
    end

    class ResumePlan < PlanOperationTool
      tool_name "resume_plan"
      description "Resume a halted plan at the stage it halted in; that stage's bake starts again. Needs flags:ramp."
      operation Operations::ResumePlan
      schema(RUN, required: %w[run_id reason])
    end
  end
end
