require "active_support"
require "active_support/core_ext/object/blank"

require "standard_flags/version"
require "standard_flags/errors"
require "standard_flags/result"
require "standard_flags/actor"
require "standard_flags/events"
require "standard_flags/reason"
require "standard_flags/evaluation"
require "standard_flags/mode"
require "standard_flags/audience"
require "standard_flags/definition"
require "standard_flags/registry"
require "standard_flags/static_rule"
require "standard_flags/semantic_version"
require "standard_flags/version_range"
require "standard_flags/client"
require "standard_flags/client_app"
require "standard_flags/stores"
require "standard_flags/client_status"
require "standard_flags/context"
require "standard_flags/memo"
require "standard_flags/reporting"
require "standard_flags/parser"
require "standard_flags/env_pin"
require "standard_flags/testing"
require "standard_flags/bucket"
require "standard_flags/runtime"
require "standard_flags/resolvers"
require "standard_flags/evaluator"
require "standard_flags/exposures"
require "standard_flags/exposures/readout"
require "standard_flags/exposures/import"
require "standard_flags/srm"
require "standard_flags/reader"
require "standard_flags/snapshot"
require "standard_flags/sensor"
require "standard_flags/payload"
require "standard_flags/delivery"
require "standard_flags/config"
require "standard_flags/notifiers/logger"
require "standard_flags/notifiers/sentry"
require "standard_flags/notifiers/metrics"
require "standard_flags/subscribers"
require "standard_flags/diagnostics"
require "standard_flags/audit_trail"
require "standard_flags/operations"
require "standard_flags/plans"
require "standard_flags/mcp"
require "standard_flags/tooling"
require "standard_flags/health_contribution"
require "standard_flags/engine" if defined?(::Rails::Engine)

module StandardFlags
  # Loaded on first reference: they need actionpack, activejob (Job,
  # PurgeJob and PlanTickJob) and standard_health (HealthCheck and
  # PlanHealthCheck), which the host brings.
  autoload :Controller, "standard_flags/controller"
  autoload :Job, "standard_flags/job"
  autoload :PurgeJob, "standard_flags/purge_job"
  autoload :PlanTickJob, "standard_flags/plan_tick_job"
  autoload :HealthCheck, "standard_flags/health_check"
  autoload :PlanHealthCheck, "standard_flags/plan_health_check"
  # The OFREP controller mixin (actionpack); StandardFlags::OFREP itself is
  # plain Ruby.
  autoload :OFREP, "standard_flags/ofrep"

  class << self
    # Declares the app's flags, normally in config/flags.rb. Replaces the
    # previous registry, so the file can be reloaded.
    def define(&block)
      builder = Registry::Builder.new
      builder.instance_eval(&block)
      @registry = builder.build
      Memo.clear!
      HealthContribution.refresh!(@registry)
      @registry
    end

    def registry
      @registry ||= Registry.empty
    end

    # Loads `config.registry_path` under `root` when it exists.
    def load_registry!(root = default_root)
      return unless root

      path = File.join(root.to_s, config.registry_path)
      load(path) if File.exist?(path)
    end

    def configure
      yield config
      subscribers.setup!
      config
    end

    def config
      @config ||= Config.new
    end

    def subscribers
      @subscribers ||= Subscribers.new
    end

    # Restores an empty registry and default config. For the gem's own specs
    # and host test harnesses; never needed in app code.
    def reset!
      subscribers.teardown!
      @registry = nil
      @config = nil
      Runtime.reset!
      Testing.reset!
    end

    def reader(for: nil)
      Reader.new(registry, Context.wrap(binding.local_variable_get(:for)))
    end

    def evaluate(key, for: nil)
      reader(for: binding.local_variable_get(:for)).evaluate(key)
    end

    # Same answer as `evaluate`, recording nothing: `variant`, `evaluate`
    # and the other asking reads claim an experiment's exposure (and a
    # `log_exposure:` flag's); `peek` only reads the ledger.
    def peek(key, for: nil)
      reader(for: binding.local_variable_get(:for)).peek(key)
    end

    def on?(key, for: nil)
      reader(for: binding.local_variable_get(:for)).on?(key)
    end

    def off?(key, for: nil)
      reader(for: binding.local_variable_get(:for)).off?(key)
    end

    def mode(key, for: nil)
      reader(for: binding.local_variable_get(:for)).mode(key)
    end

    def variant(key, for: nil)
      reader(for: binding.local_variable_get(:for)).variant(key)
    end

    # `{ item => variant }` for many units of one flag, claiming each unit's
    # exposure as `variant` would, in at most four queries: memberships
    # (only when the rule has members or cohorts), exposures, then a rule
    # lock and one claim for every unit not yet exposed. Items are records
    # or keys of the flag's unit, or Contexts / Hashes of actors (as `for:`
    # takes them).
    #
    #   StandardFlags.variants(:home_hero, for: accounts) # => { account => "savings", ... }
    def variants(key, for:)
      evaluations(key, for: binding.local_variable_get(:for)).transform_values(&:variant)
    end

    # The same, as Evaluations (each with its `exposure`).
    def evaluations(key, for:)
      Exposures.evaluations(registry, key, binding.local_variable_get(:for))
    end

    def snapshot(for: nil)
      Snapshot.build(registry, Context.wrap(binding.local_variable_get(:for)))
    end

    def sensor(key, for: nil, report: true, &block)
      raise ArgumentError, "sensor needs a block" unless block

      Sensor.run(reader(for: binding.local_variable_get(:for)), key, report: report, &block)
    end

    # Raises StandardFlags::FeatureDisabled unless the flag is enabled (on,
    # or a mode past its first value). StandardFlags::Controller renders it
    # as a `feature_disabled` denial.
    def require!(key, for: nil)
      return true if reader(for: binding.local_variable_get(:for)).enabled?(key)

      raise FeatureDisabled, key
    end

    # What `audience` is told, evaluated `for:` a target or context.
    # `client:` (a Client or Hash) replaces the context's client.
    #
    # * `format: :flat` (the default): `{ wire_name => value }`, the Inertia
    #   prop (StandardFlags::Payload).
    # * `format: :ofrep`: OFREP's bulk response body,
    #   `{ "flags" => [...], "metadata" => { "version" => etag } }`, with
    #   `min_client:` and tombstones' static wires applied
    #   (StandardFlags::Delivery), for bootstrap responses, device check-ins
    #   and MCP whoami.
    def payload(audience, for: nil, client: nil, format: :flat)
      context = Context.wrap(binding.local_variable_get(:for), client: client)
      case format
      when :flat then Payload.build(registry, audience, context)
      when :ofrep then Delivery.build(audience, context, registry: registry).to_h
      else raise ArgumentError, "format: must be :flat or :ofrep, not #{format.inspect}"
      end
    end

    # Reads the runtime memberships of many units in one query and memoises
    # them for the current unit of work, so evaluating a flag for each record
    # in a loop doesn't run a query per record:
    #
    #   StandardFlags.preload(:organization, organizations)
    #   organizations.each { |org| StandardFlags.on?(:new_checkout, for: { organization: org }) }
    #
    # Takes records or keys. A no-op unless runtime rules are on and a unit
    # of work (request, job, executor block) is open.
    def preload(unit, records_or_keys)
      Runtime.preload(unit, records_or_keys)
    end

    # The digest of the flat payload (an ETag for it). The OFREP format
    # carries its own, as `metadata.version`.
    def payload_digest(audience, for: nil, client: nil)
      Payload.digest(payload(audience, for: binding.local_variable_get(:for), client: client))
    end

    private

    def default_root
      ::Rails.root if defined?(::Rails) && ::Rails.respond_to?(:root)
    end
  end
end

# standard_health 0.9+ registers this check by default and lists forbidden
# pins on /diagnostics/env. Registered last: when standard_health has already
# run its load hooks, ActiveSupport runs this hook immediately, so everything
# the hook calls (StandardFlags.registry, .config) must already be defined.
ActiveSupport.on_load(:standard_health, &StandardFlags::HealthContribution::HOOK)
