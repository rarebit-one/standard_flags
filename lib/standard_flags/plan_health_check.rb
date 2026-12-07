require "standard_health/check"

module StandardFlags
  # A standard_health row for rollout plans alone. StandardFlags::HealthCheck
  # already carries the same warnings once config/flags.rb declares a plan;
  # register this one for a row of its own, a different name, or
  # `warn_as: :fail`:
  #
  #   StandardHealth.configure do |c|
  #     c.register_check :flag_plans, StandardFlags::PlanHealthCheck
  #   end
  #
  # Warns for every halted plan until someone resumes or cancels it (or a
  # new plan supersedes it), for a running plan the tick can't move on (its
  # `last_error`), for a running plan nothing has ticked for `stale_after`
  # seconds, and when the plan runs can't be read (see
  # Plans.health_warnings). As with HealthCheck, warnings ride on an :ok row
  # unless `warn_as: :fail`. Non-critical by default. Loaded on first
  # reference, so apps without standard_health never touch it.
  class PlanHealthCheck < ::StandardHealth::Check
    WARNING_LABEL = "StandardFlags::PlanHalted".freeze

    attr_reader :warn_as, :stale_after

    def initialize(name: :standard_flags_plans, critical: false, warn_as: :ok, stale_after: Plans::STALE_AFTER)
      super(name: name, critical: critical)
      raise ArgumentError, "warn_as: must be :ok or :fail" unless %i[ok fail].include?(warn_as)

      @warn_as = warn_as
      @stale_after = stale_after
    end

    def run
      warnings = nil
      timing = with_timing { warnings = Plans.health_warnings(stale_after: stale_after) }
      return timing unless timing[:status] == :ok
      return timing if warnings.empty?
      return timing.merge(warnings: warnings) if warn_as == :ok

      timing.merge(status: :fail, error: warnings.join("; "), error_class: WARNING_LABEL, warnings: warnings)
    end
  end
end
