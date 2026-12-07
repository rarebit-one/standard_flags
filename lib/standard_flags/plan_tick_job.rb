module StandardFlags
  # Runs one rollout plan tick (StandardFlags::Plans.tick!): advances each
  # running plan whose stage has baked, reached its sample and passed its
  # guards, and halts those a guard trips or that stay thin. Schedule it with
  # the app's job scheduler, for example every 5 minutes as a SolidQueue
  # recurring task:
  #
  #   # config/recurring.yml
  #   production:
  #     standard_flags_plan_tick:
  #       class: StandardFlags::PlanTickJob
  #       schedule: every 5 minutes
  #
  # Ticks are single-flight (a Postgres advisory lock), so an overlapping
  # run returns at once. Autoloaded on first reference, which loads
  # ActiveJob.
  class PlanTickJob < ::ActiveJob::Base
    def perform
      Plans.tick!
    end
  end
end
