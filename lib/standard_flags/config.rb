module StandardFlags
  # Runtime settings, set from `config/initializers/standard_flags.rb`:
  #
  #   StandardFlags.configure do |config|
  #     config.evaluate_sample_rate = 0.01
  #   end
  #
  # Flags themselves are declared in config/flags.rb with StandardFlags.define.
  class Config
    # Fraction (0.0..1.0) of evaluations that emit `evaluate.standard_flags`.
    attr_accessor :evaluate_sample_rate
    # Logger for the Logger subscriber; defaults to Rails.logger.
    attr_accessor :logger
    # Off by default: Rails.error already carries rejected and forbidden pins
    # to an error tracker wired to it. Turn on only when it isn't, or you get
    # each warning twice.
    attr_accessor :sentry_enabled
    # Sentry::Metrics counters, when sentry-ruby is loaded.
    attr_accessor :metrics_enabled
    attr_accessor :metric_prefix
    # The registry file loaded on boot and on every code reload.
    attr_accessor :registry_path
    # Where `flags:refs` looks for flag reads.
    attr_accessor :refs_paths
    attr_accessor :refs_extensions
    # Outputs of `standard_flags:manifest`, `standard_flags:typescript` and
    # `standard_flags:kotlin`. `kotlin_package` is the generated file's
    # package (nil writes none).
    attr_accessor :manifest_path
    attr_accessor :typescript_path
    attr_accessor :kotlin_path, :kotlin_package
    # `call(controller, denial)` replaces the default `requires_flag` response.
    attr_accessor :controller_responder
    # Whose wire name `requires_flag` reports in `meta.feature`.
    attr_accessor :default_audience
    # Client context. StandardFlags::Controller reads the calling client from
    # these request headers (`{ platform:, version:, build: }` => header
    # name) unless `read_client_headers` is false; a platform outside
    # `client_platforms` is dropped.
    attr_accessor :client_headers, :client_platforms, :read_client_headers
    # The client audiences this app serves (see StandardFlags::Audience):
    # an Array of names, or a Hash of name => `{ public:, unit: }`. nil (the
    # default) means every audience a flag exposes to, none of them public.
    # When set, every `expose:` and tombstone `serve:` audience must be
    # declared here, or the registry refuses to build.
    attr_reader :audiences
    # Runtime rules (rules stored in the app's database, between the ENV pin
    # and the code default). Off by default; when off, nothing touches a
    # database and ActiveRecord is never loaded. Turn on only after running
    # `bin/rails g standard_flags:migrations` and migrating.
    attr_accessor :runtime_rules
    # Seconds between checks of the stored revision. Each check is one query;
    # rules reload only when the revision has moved.
    attr_accessor :refresh_interval
    # Where runtime rules are read from. nil means the ActiveRecord store;
    # pass a StandardFlags::Runtime::MemoryStore (or any Store) to run
    # without a database.
    attr_accessor :runtime_store
    # Where rollout plan runs are kept. nil means the ActiveRecord store
    # (standard_flags_plan_runs, from the migrations generator) when runtime
    # rules live in the ActiveRecord store, else a Plans::MemoryStore per
    # runtime store. Set it when a custom runtime_store is used with plans.
    attr_accessor :plan_store
    # `call(error, context)` replaces Rails.error for every report the gem
    # makes (rejected and forbidden pins, unknown flags, evaluation errors,
    # invalid runtime rules, runtime store failures). nil uses Rails.error;
    # a reporter that raises falls back to it.
    attr_reader :error_reporter
    # `call(segment_name, context)` answers whether the context belongs to an
    # app-defined segment. nil skips segment conditions. Through the
    # OpenFeature provider the context's actors are unit keys (strings), not
    # records, so a resolver used there must handle both.
    attr_accessor :segment_resolver

    # The write path's policy hook: `call(actor, scope, key)` is truthy when
    # `actor` may use `scope` ("flags:read", "flags:write" or "flags:ramp")
    # on `key` (a flag key Symbol, or "cohort:<key>"). The default allows
    # StandardFlags::Actor.system actors and nobody else.
    attr_reader :authorize
    # Value-aware write policy: `call(change)` runs inside every write's
    # transaction, after the change is made and before its audit row, with
    # a StandardFlags::Operations::Change (the operation, the flag or
    # cohort, the actor, and the state before and after). Return nil or
    # true to allow; false, a message String or an Array of messages to
    # refuse. A refusal (or a hook that raises, which is also reported)
    # rolls the write back with no audit row and fails it with :refused.
    # nil (the default) checks nothing.
    attr_reader :validate_write
    # Read-time policy: `call(rule, definition)` runs for each stored rule
    # whenever the rules load. Return nil or true to keep the rule; false or
    # a message String to drop it, so the flag serves as if no rule were
    # stored. A filter that raises drops the rule too. Dropped rules are
    # health check and diagnostics warnings. `definition` is nil for a rule
    # whose flag is not declared. nil (the default) keeps every rule.
    attr_reader :rule_filter
    # When true, flag audit rows are written inside the flag's transaction
    # even when standard_audit is configured to write from a job
    # (`config.async`): the gem wraps its audit write in
    # `StandardAudit.batch`, which inserts the row as the block ends. Off by
    # default (rows are written as standard_audit is configured).
    attr_accessor :synchronous_audit
    # `call` returns the actor for an operation called without `actor:`.
    # Defaults to `Current.user` when the app defines Current with a `user`.
    attr_reader :actor_resolver
    # Write-time limits (never checked on read): live members per rule or
    # cohort, unit keys per operation, cohorts attached to one rule, and the
    # size of a rule's conditions in bytes of JSON.
    attr_accessor :max_members, :max_keys_per_operation, :max_cohorts_per_rule, :max_conditions_bytes
    # Seconds a removed or expired membership is kept (so it can be
    # restored) before `flags:purge` / StandardFlags::PurgeJob deletes it.
    attr_accessor :membership_retention
    # How long exposures are kept: nil (the default) keeps them; seconds, or
    # `call(key)` returning seconds (or nil to keep that flag's), deletes
    # older ones of stopped rules through `flags:exposures:purge` and
    # PurgeJob. A running or paused rule's are never purged, whatever this
    # says.
    attr_reader :exposure_retention
    # `call(counts, key:)` filters exposure counts before any gem surface
    # (MCP tools, the admin page, flags:exposures:reconcile,
    # flags:import_exposures) shows them, for
    # small-cell suppression: `counts` is `{ value => Integer }`; return the
    # same keys with an Integer to show, or nil to suppress. A changed or
    # suppressed cell hides the totals and test statistics that could
    # reveal it; a filter that raises suppresses everything. nil (the
    # default) shows counts as they are.
    attr_reader :count_filter
    # The fewest exposures a sample ratio check tests; below it, or below 5
    # expected per weighted variant, the sample is thin.
    attr_accessor :srm_minimum
    # Where `flags:import_exposures SOURCE=<name>` reads an existing ledger
    # from: `{ name => Exposures::Import::Source }`, added with
    # `exposure_source`.
    attr_reader :exposure_sources
    # Whether each process records which flags it evaluated, writing
    # standard_flags_rules.last_evaluated_at for `flags:stale`, and at most
    # how often (seconds) it writes.
    attr_accessor :track_evaluations, :evaluation_tracking_interval
    # Whether each process counts evaluations of compat flags that declare
    # `until_clients:` (hits and the oldest client version per platform),
    # writing them to standard_flags_compat_stats at most every
    # `evaluation_tracking_interval` seconds. Off by default; needs runtime
    # rules and the compat stats migration.
    attr_accessor :track_compat
    # When true, `requires_client_version` also answers 426 to a request
    # whose platform or version is unknown. Off by default: an unknown build
    # is never forced to upgrade.
    attr_accessor :require_client_version

    DEFAULT_CLIENT_HEADERS = { platform: "X-Client-Platform", version: "X-Client-Version", build: "X-Client-Build" }.freeze
    DEFAULT_CLIENT_PLATFORMS = %w[android ios web desktop].freeze
    DEFAULT_AUTHORIZE = ->(actor, _scope, _key) { actor.is_a?(Actor) && actor.system? }
    DEFAULT_ACTOR_RESOLVER = -> { ::Current.user if defined?(::Current) && ::Current.respond_to?(:user) }

    attr_writer :strict, :env_source
    attr_reader :extra_notifiers

    def initialize
      @evaluate_sample_rate = 0.0
      @logger = nil
      @sentry_enabled = false
      @metrics_enabled = true
      @metric_prefix = "standard_flags"
      @registry_path = "config/flags.rb"
      @refs_paths = %w[app lib config]
      @refs_extensions = %w[rb erb rake haml slim jbuilder]
      @manifest_path = "config/flags.manifest.json"
      @typescript_path = "app/javascript/types/standard_flags.d.ts"
      @kotlin_path = "config/StandardFlags.kt"
      @kotlin_package = nil
      @controller_responder = nil
      @default_audience = :web
      @client_headers = DEFAULT_CLIENT_HEADERS
      @client_platforms = DEFAULT_CLIENT_PLATFORMS
      @read_client_headers = true
      @audiences = nil
      @runtime_rules = false
      @refresh_interval = 5
      @runtime_store = nil
      @plan_store = nil
      @segment_resolver = nil
      @error_reporter = nil
      @authorize = DEFAULT_AUTHORIZE
      @actor_resolver = DEFAULT_ACTOR_RESOLVER
      @validate_write = nil
      @rule_filter = nil
      @synchronous_audit = false
      @max_members = 10_000
      @max_keys_per_operation = 1_000
      @max_cohorts_per_rule = 20
      @max_conditions_bytes = 64 * 1024
      @membership_retention = 90 * 86_400
      @exposure_retention = nil
      @count_filter = nil
      @srm_minimum = 100
      @exposure_sources = {}
      @track_evaluations = true
      @evaluation_tracking_interval = 3_600
      @track_compat = false
      @require_client_version = false
      @strict = nil
      @env_source = nil
      @extra_notifiers = []
    end

    # Unknown keys and kind mismatches raise when strict. Defaults to true
    # everywhere except a production Rails process.
    def strict?
      return @strict unless @strict.nil?

      !(defined?(::Rails) && ::Rails.respond_to?(:env) && ::Rails.env.production?)
    end

    # Where ENV pins are read from. Anything that responds to `[]`.
    def env_source
      @env_source || ENV
    end

    def audiences=(value)
      @audiences = Audience.normalize(value)
    end

    def error_reporter=(reporter)
      raise ArgumentError, "error_reporter must respond to call(error, context)" unless reporter.nil? || reporter.respond_to?(:call)

      @error_reporter = reporter
    end

    def authorize=(policy)
      raise ArgumentError, "authorize must respond to call(actor, scope, key)" unless policy.respond_to?(:call)

      @authorize = policy
    end

    def validate_write=(hook)
      raise ArgumentError, "validate_write must respond to call(change)" unless hook.nil? || hook.respond_to?(:call)

      @validate_write = hook
    end

    def rule_filter=(filter)
      raise ArgumentError, "rule_filter must respond to call(rule, definition)" unless filter.nil? || filter.respond_to?(:call)

      @rule_filter = filter
    end

    def count_filter=(filter)
      raise ArgumentError, "count_filter must respond to call(counts, key:)" unless filter.nil? || filter.respond_to?(:call)

      @count_filter = filter
    end

    def exposure_retention=(retention)
      unless retention.nil? || retention.respond_to?(:call) || (retention.is_a?(Numeric) && !retention.negative?)
        raise ArgumentError, "exposure_retention must be nil, seconds, or respond to call(key)"
      end

      @exposure_retention = retention
    end

    # Names an existing exposure ledger to import into `key`'s rule (see
    # Exposures::Import). The block returns the rows, given the delta
    # cutoff (nil for every row): an ActiveRecord relation, read in batches
    # through `columns:` (`{ unit_key:, value:, exposed_at: }`, each a column
    # of the relation, by default those names), or any Enumerable of rows
    # (Hashes with those keys, `[unit_key, value, exposed_at]` Arrays, or
    # objects answering them).
    #
    #   config.exposure_source(:hero_ledger, key: :home_hero,
    #                          columns: { unit_key: "visitor_id", value: "variant", exposed_at: "created_at" }) do
    #     LegacyExposure.where(experiment: "home_hero")
    #   end
    def exposure_source(name, key:, columns: {}, &rows)
      raise ArgumentError, "exposure_source needs a block returning the rows" unless rows

      @exposure_sources[name.to_s] = Exposures::Import::Source.build(name: name, key: key, columns: columns, rows: rows)
    end

    def actor_resolver=(resolver)
      raise ArgumentError, "actor_resolver must respond to call" unless resolver.nil? || resolver.respond_to?(:call)

      @actor_resolver = resolver
    end

    # Adds a subscriber that responds to `call(event_name, payload)` for every
    # `*.standard_flags` event.

    def add_notifier(notifier)
      raise ArgumentError, "notifier must respond to call(event_name, payload)" unless notifier.respond_to?(:call)

      @extra_notifiers << notifier unless @extra_notifiers.include?(notifier)
      notifier
    end
  end
end
