require "standard_flags/runtime/values"
require "standard_flags/runtime/rule_filter"
require "standard_flags/runtime/rule_snapshot"
require "standard_flags/runtime/store"
require "standard_flags/runtime/memory_store"
require "standard_flags/runtime/evaluation_tracker"
require "standard_flags/runtime/compat_tracker"
require "standard_flags/runtime/cache"
require "standard_flags/runtime/resolver"

module StandardFlags
  # Runtime rules: per-flag rules stored in the app's own database, read
  # between the ENV pin and the code default. Opt in with
  # `config.runtime_rules = true` after running the migrations generator.
  #
  # Nothing here touches ActiveRecord unless runtime rules are on and no
  # other store is configured; the ActiveRecord store and its models are
  # required only then.
  module Runtime
    # Declared, not required: each loads ActiveRecord, so it loads only when
    # first used (by default_store). Tools that load every autoload, such as
    # Sorbet's tapioca, still see them.
    autoload :ActiveRecordStore, "standard_flags/runtime/active_record_store"
    autoload :Models, "standard_flags/runtime/models"

    MEMBERSHIPS_MEMO = :standard_flags_runtime_memberships
    SNAPSHOT_MEMO = :standard_flags_runtime_snapshot
    EXPOSURES_MEMO = :standard_flags_runtime_exposures

    # What a running rule's split leaves for the exposure ledger: the rule
    # and epoch, the unit key, the value served (nil until the evaluator
    # fills in what was served outside the percentage), whether the flag is
    # sticky, and whether the ledger already held this exposure.
    Candidate = Data.define(:rule_id, :key, :epoch, :unit, :unit_key, :value, :sticky, :existing) do
      def inspect
        "#<StandardFlags::Runtime::Candidate key=:#{key} unit=#{unit} epoch=#{epoch} value=#{value.inspect}>"
      end
      alias_method :to_s, :inspect

      # Data#pretty_print would print every member, the unit key included.
      def pretty_print(q)
        q.text(inspect)
      end
    end

    # What `memberships` returns, and memoises for the rest of the unit of
    # work, when the lookup failed.
    LOOKUP_FAILED = Object.new.tap { |o| def o.inspect = "#<StandardFlags::Runtime::LOOKUP_FAILED>" }.freeze

    # Stands in for a unit key whose `from:` or `key:` raised.
    UNRESOLVED = Object.new.tap { |o| def o.inspect = "#<StandardFlags::Runtime::UNRESOLVED>" }.freeze

    class << self
      # A monotonic clock for refresh intervals (specs only).
      # @api private
      attr_writer :clock

      # On when the app turned runtime rules on, or a spec used `with_rule`
      # and friends.
      def enabled?
        !test_store.nil? || StandardFlags.config.runtime_rules == true
      end

      def store
        test_store || StandardFlags.config.runtime_store || default_store
      end

      # The process cache for the current store. Test stores are checked on
      # every evaluation; in-memory revision checks cost nothing.
      def cache
        current = store
        @cache = nil unless @cache&.store.equal?(current)
        @cache ||= Cache.new(current, interval: current.equal?(test_store) ? 0 : nil, clock: method(:now))
      end

      # The rules snapshot. Inside a unit of work the first call pins it, so
      # every evaluation in that request or job sees one revision; outside
      # one, each call reads the process cache.
      def snapshot
        current = cache
        Memo.fetch([ SNAPSHOT_MEMO, current ]) { current.snapshot }
      end

      # The flag's unit key in `context`, through the unit's `from:` and
      # `key:`; nil when the flag has no unit or the context has no actor for
      # it. A `from:` like `->(ctx) { ctx.account }` on a context without an
      # account reads as no actor; anything else a host lambda raises
      # propagates.
      def unit_key(registry, definition, context)
        return nil unless definition.unit

        registry.units[definition.unit]&.key_from(context)
      rescue NoMethodError => e
        raise unless e.receiver.equal?(context)
      end

      # Moves the stored revision on inside a write (`tx` is the store's
      # transaction) and returns it. Every write calls this; stores take the
      # number from a sequence, so it is never reused after a rollback.
      def bump_revision!(tx)
        tx.bump_revision
      end

      # Why config.rule_filter dropped `key`'s stored rule, or nil (also with
      # runtime rules off). Never raises.
      def dropped_reason(key)
        enabled? ? snapshot.dropped[key.to_sym] : nil
      rescue StandardError
        nil
      end

      # See Cache#expire!.
      def expire!
        @cache&.expire!
      end

      # Which flags this process evaluated, for last_evaluated_at.
      def tracker
        @tracker ||= EvaluationTracker.new
      end

      # Compat window hit counts for this process.
      def compat_tracker
        @compat_tracker ||= CompatTracker.new
      end

      # Counts one evaluation of a compat flag with `until_clients:`, when
      # `config.track_compat` and runtime rules are on and the read isn't an
      # operator's. Called by the Evaluator; never raises.
      def track_compat(definition, context)
        return unless StandardFlags.config.track_compat && enabled? && !CompatTracker.untracked?

        compat_tracker.hit(definition, context.client)
      rescue StandardError
        nil
      end

      # The stored compat stats for `keys` (all when nil), or nil when the
      # store doesn't keep them. Raises when the store can't be read.
      def compat_stats(keys = nil)
        store.compat_stats(keys&.map(&:to_s))
      end

      # Called by Memo::Hook when a unit of work ends, after its evaluations:
      # flushes the EvaluationTracker and the CompatTracker if they are due
      # (at most once per `config.evaluation_tracking_interval` per process).
      # Never raises.
      def unit_of_work_complete!
        return unless enabled?

        @tracker&.flush(store, now)
        # With tracking on, the tracker flushes even before any hit, so each
        # compat flag's tracking marker is written.
        compat_tracker.flush(store, now) if StandardFlags.config.track_compat
      rescue StandardError
        nil
      end

      # Live memberships of one unit key across every rule and cohort: one
      # store read per unit key per unit of work, memoised through Memo. A
      # failed read is reported once and memoised as LOOKUP_FAILED, so an
      # outage costs one failed query per unit per unit of work.
      def memberships(unit, unit_key)
        Memo.fetch([ MEMBERSHIPS_MEMO, unit, unit_key ]) do
          store.memberships(unit, [ unit_key ]).freeze
        rescue StandardError => e
          read_failed(:memberships, e)
          LOOKUP_FAILED
        end
      end

      # Whether the store keeps the exposure ledger. Never raises.
      def exposures?
        enabled? && store.exposures?
      rescue StandardError
        false
      end

      # Ids of the running rules whose flags log exposures for `unit`: what
      # one exposure read covers.
      def exposure_rule_ids(registry, unit)
        snapshot.rules.each_value.filter_map do |rule|
          definition = registry[rule.key]
          rule.id if rule.running? && !rule.id.nil? && definition&.logs_exposures? && definition.unit == unit
        end
      end

      # The unit's exposure on `rule` in its current epoch, nil, or
      # LOOKUP_FAILED. One store read per unit key per unit of work covers
      # every rule that logs exposures for the unit (memoised, like
      # memberships); a failed read is reported once.
      def exposure(registry, unit, unit_key, rule)
        found = exposures_of(registry, unit, unit_key)
        return found if found.equal?(LOOKUP_FAILED)

        found.find { |exposure| exposure.rule_id == rule.id && exposure.epoch == rule.exposure_epoch }
      end

      def exposures_of(registry, unit, unit_key)
        Memo.fetch([ EXPOSURES_MEMO, unit, unit_key ]) do
          ids = exposure_rule_ids(registry, unit)
          ids.empty? ? [].freeze : store.exposures(unit, [ unit_key ], ids).freeze
        rescue StandardError => e
          read_failed(:exposures, e)
          LOOKUP_FAILED
        end
      end

      # Fills the exposure memo for many unit keys of one unit with a single
      # read (StandardFlags.variants). Never raises; returns the number of
      # keys read.
      def preload_exposures(registry, unit, unit_keys)
        return 0 unless exposures? && Memo.active?

        keys = unit_keys.uniq.reject { |key| Memo.key?([ EXPOSURES_MEMO, unit, key ]) }
        ids = exposure_rule_ids(registry, unit)
        return 0 if keys.empty? || ids.empty?

        found = store.exposures(unit, keys, ids).group_by(&:unit_key)
        keys.each { |key| Memo.write([ EXPOSURES_MEMO, unit, key ], (found[key] || []).freeze) }
        keys.size
      rescue StandardError => e
        read_failed(:exposures, e)
        0
      end

      # Puts a claimed exposure into the unit's memoised list, so later
      # reads in the unit of work see it without a query.
      def remember_exposure(exposure)
        memo_key = [ EXPOSURES_MEMO, exposure.unit.to_sym, exposure.unit_key ]
        return unless Memo.key?(memo_key)

        current = Memo.fetch(memo_key) { [] }
        return if current.equal?(LOOKUP_FAILED)

        kept = current.reject { |e| e.rule_id == exposure.rule_id && e.epoch == exposure.epoch }
        Memo.write(memo_key, (kept + [ exposure ]).freeze)
      end

      # Rebuilds the exposure counts of those flags' rules (every rule when
      # nil) from the ledger. Returns `[[key, before, after], ...]` for the
      # rules whose counts were wrong. Run by `flags:exposures:reconcile`.
      def reconcile_exposures!(keys = nil)
        changed = store.reconcile_exposures(keys&.map(&:to_s))
        Reporting.instrument(:exposures_reconciled, rules: changed.size)
        changed
      end

      # Deletes exposures older than `config.exposure_retention` allows, for
      # stopped rules only: a running or paused rule's exposures are never
      # purged, whatever the policy says, since purging them would re-roll
      # its units when it serves (or resumes). Draft rules have none. A
      # stopped flag that a running or halted rollout plan targets is spared
      # too: the plan may resume, and its ledger is the plan's evidence
      # (Plans.active_flag_keys; when the plan runs can't be read, nothing
      # is purged and the error is raised).
      # Returns `{ key => deleted }`; empty when no retention is configured.
      # Run by `flags:exposures:purge` and PurgeJob.
      def purge_exposures!(now: Time.now.utc)
        retention = StandardFlags.config.exposure_retention
        return {} if retention.nil? || !exposures?

        stopped = store.load.rules.select(&:stopped?)
        spared = stopped.empty? ? Set.new : Plans.active_flag_keys
        cutoffs = stopped.each_with_object({}) do |rule, found|
          next if spared.include?(rule.key)

          seconds = retention.respond_to?(:call) ? retention.call(rule.key) : retention
          found[rule.key] = now - seconds if seconds
        end
        deleted = cutoffs.empty? ? {} : store.purge_exposures(cutoffs)
        Reporting.instrument(:exposures_purged, rules: deleted.size, deleted: deleted.values.sum)
        deleted
      end

      # Fills the memo for many units of one kind with a single read, so a
      # loop over records doesn't run one membership query per record.
      # Returns the number of keys read (0 when nothing needed reading).
      #
      # Never raises for a store error or a raising `key:`: it reports once
      # and returns 0 without memoising, and each evaluation then reads (or
      # fails) on its own.
      def preload(unit, records_or_keys, registry: StandardFlags.registry)
        return 0 unless enabled? && Memo.active?

        unit = unit.to_sym
        declared = registry.units[unit]
        raise ArgumentError, "unknown unit :#{unit}" unless declared

        preload_keys(declared, unit, records_or_keys, registry)
      end

      # The state of the runtime layer, for diagnostics and the health check.
      # `ready` is false only when the store answered that its tables are
      # missing; `unreachable` names the error class when it couldn't answer.
      def status(registry: StandardFlags.registry)
        snapshot = self.snapshot
        readiness = self.readiness
        {
          enabled: true,
          store: store.class.name,
          ready: readiness == true,
          unreachable: (readiness unless readiness == true || readiness == false),
          warnings: store_warnings + ledger_warnings(registry) +
                    public_targeting(registry, snapshot).map { |found| public_targeting_message(found) } +
                    snapshot.dropped.sort.map { |key, reason| RuleFilter.message(key, reason) } +
                    snapshot.filter_failed.sort.map { |key, reason| RuleFilter.kept_message(key, reason) } +
                    shadowed(registry, snapshot).map { |key| shadowed_message(key) },
          loaded: snapshot.loaded,
          stale: snapshot.stale,
          revision: snapshot.revision,
          age: snapshot.age,
          loaded_at: snapshot.loaded_at&.iso8601,
          rules: snapshot.rules.values.sort_by(&:key).map { |rule| rule_status(registry, rule) },
          dropped: snapshot.dropped.sort.map { |key, reason| { key: key, reason: reason } }
        }
      end

      # Keys of stored rules a static rule with precedence :over hides that
      # would serve something, or still hold members: running or stopped, or
      # with direct members. A paused or draft rule with no members is left
      # alone, so pausing it and removing its members clears the warning.
      def shadowed(registry, snapshot)
        registry.static_rules.select do |key, static|
          stored = snapshot.rule(key)
          static.over? && stored && (stored.running? || stored.stopped? || stored.members?)
        end.keys.sort
      end

      def shadowed_message(key)
        "stored rule for :#{key} is never served: a static rule in code takes precedence (precedence :over); " \
          "Pause it and remove its members to clear this"
      end

      # The rule that decides for `key`: its stored rule, its static rule, or
      # nil. Touches the store only when runtime rules are on.
      def effective_rule(registry, key)
        static = registry.static_rule(key)
        return static&.rule unless enabled?

        stored = snapshot.rule(key)
        static ? static.pick(stored) : stored
      end

      # Hard-deletes memberships removed or expired more than
      # `config.membership_retention` ago. Returns `{ removed:, expired: }`.
      # Run by `flags:purge` and StandardFlags::PurgeJob.
      def purge!(before: Time.now.utc - StandardFlags.config.membership_retention)
        counts = store.purge(before: before)
        Reporting.instrument(:purge, **counts, before: before.utc.iso8601)
        expire!
        counts
      end

      # Whether the store's tables exist. Never raises: false when they are
      # missing or the store can't be reached.
      def ready?
        readiness == true
      end

      # true, false (tables missing), or the class name of the error that
      # stopped the store from answering. Never raises.
      def readiness
        store.ready? ? true : false
      rescue StandardError => e
        (e.cause_class if e.is_a?(StoreError)) || e.class.name
      end

      # Called by the engine after boot. With runtime rules on, adds
      # `unit_key` to ActiveRecord::Base's filter once ActiveRecord loads, and
      # loads the ActiveRecord store when it will be used, so the first
      # request doesn't pay for the require. With them off, does nothing.
      def boot!
        return unless StandardFlags.config.runtime_rules == true

        ActiveSupport.on_load(:active_record) { StandardFlags::Runtime.filter_unit_keys!(self) }
        default_store if StandardFlags.config.runtime_store.nil?
      end

      # Adds `unit_key` to `base.filter_attributes` (ActiveRecord::Base),
      # which SQL logs filter binds through. Global, so the name is narrow;
      # idempotent.
      def filter_unit_keys!(base)
        current = base.filter_attributes
        base.filter_attributes = current + [ :unit_key ] unless current.any? { |f| f.to_s == "unit_key" }
      end

      # Drops the cache (the default store and its loaded models stay).
      def reset!
        @cache = nil
        @clock = nil
        @tracker = nil
        @compat_tracker = nil
      end

      # The stored string for a Ruby value: true/false become "on"/"off".
      def wire(value)
        case value
        when nil then nil
        when true then "on"
        when false then "off"
        else value.to_s
        end
      end

      # `[{ key:, audience: }, ...]` for flags exposed to a public audience
      # whose stored rule has members or attached cohorts. Pre-auth answers
      # are public: anyone who knows (or guesses) an install key reads what
      # it gets, so a membership there is visible to the world.
      def public_targeting(registry, snapshot)
        declared = StandardFlags.config.audiences
        return [] if declared.nil?

        public = declared.values.select(&:public?).map(&:name)
        return [] if public.empty?

        snapshot.rules.values.sort_by(&:key).filter_map do |rule|
          definition = registry[rule.key]
          audience = definition && (definition.audiences & public).first
          next unless audience && targeted?(rule)

          { key: rule.key, audience: audience }
        end
      end

      def public_targeting_message(found)
        ":#{found[:key]} is exposed to public audience :#{found[:audience]} and its runtime rule has members or " \
          "cohorts; pre-auth answers are public, so use unguessable install keys"
      end

      # Logs (through the `public_targeting.standard_flags` event) each flag
      # public_targeting finds, once per process, whenever rules load.
      def warn_public_targeting(snapshot)
        public_targeting(StandardFlags.registry, snapshot).each do |found|
          Reporting.once(:public_targeting, found[:key]) { Reporting.instrument(:public_targeting, found) }
        end
      rescue StandardError
        nil
      end

      private

      def now
        @clock ? @clock.call : Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def test_store
        Testing.runtime_store if Testing.active?
      end

      def default_store
        @default_store ||= ActiveRecordStore.new
      end

      def preload_keys(declared, unit, records_or_keys, registry)
        keys = Array(records_or_keys).filter_map { |item| declared.key_for(item) }
        preload_unit_keys(unit, keys, registry: registry)
      rescue StandardError => e
        read_failed(:preload, e)
        0
      end

      public

      # `preload` for unit keys already resolved (through `key_from` on a
      # context, say), so a unit's `key:` isn't applied to them again.
      # Never raises; returns the number of keys read.
      # @api private
      def preload_unit_keys(unit, unit_keys, registry: StandardFlags.registry)
        return 0 unless enabled? && Memo.active?

        keys = unit_keys.uniq.reject { |key| Memo.key?([ MEMBERSHIPS_MEMO, unit, key ]) }
        return 0 if keys.empty? || !snapshot.member_rules?(registry, unit)

        found = store.memberships(unit, keys).group_by(&:unit_key)
        keys.each { |key| Memo.write([ MEMBERSHIPS_MEMO, unit, key ], (found[key] || []).freeze) }
        keys.size
      rescue StandardError => e
        read_failed(:preload, e)
        0
      end

      # Reports a failed read (or exposure write) once per kind and error
      # class. A store's own StoreError is already free of unit keys;
      # anything else (a host `key:` lambda, say) is reported by class
      # only, since its message could quote one.
      def read_failed(kind, error)
        name = (error.cause_class if error.is_a?(StoreError)) || error.class.name
        Reporting.once(:runtime_read, kind, name) do
          safe = error.is_a?(StoreError) ? error : StoreError.new("#{kind} failed: #{error.class}", cause_class: name)
          Reporting.report(safe, runtime: kind.to_s)
        end
      end

      private

      def store_warnings
        Array(store.warnings)
      rescue StandardError
        []
      end

      # Only for an app that declares flags which log exposures.
      def ledger_warnings(registry)
        return [] if exposures? || registry.keys.none? { |key| registry[key].logs_exposures? }

        [ "the store keeps no exposure ledger (for the ActiveRecord store, standard_flags_exposures is missing), " \
          "so experiments are not sticky and record no exposures; run bin/rails g standard_flags:migrations and migrate" ]
      end

      def targeted?(rule)
        rule.members? || rule.cohort_attachments.any?
      rescue StandardError
        false
      end

      def rule_status(registry, rule)
        orphan = if registry.tombstoned?(rule.key) then :tombstoned
        elsif !registry.key?(rule.key) then :undeclared
        end
        { key: rule.key, status: rule.status, percentage_bps: rule.percentage_bps, member_count: rule.member_count,
          cohorts: rule.cohort_attachments.map(&:first), orphan: orphan }
      end
    end
  end
end
