module StandardFlags
  module Runtime
    # Raised by a store when it can't read. The message names the failing
    # read and the underlying error class, never a unit key.
    class StoreError < StandardFlags::Error
      # The class name of the error underneath, which is deliberately not
      # kept as `cause` (a driver message can quote a unit key).
      attr_reader :cause_class

      def initialize(message, cause_class: nil)
        super(message)
        @cause_class = cause_class
      end
    end

    # Where runtime rules come from. The read path calls four methods:
    #
    # * revision                     — the current standard_flags_state
    #                                  revision (Integer), or nil when there
    #                                  is none yet; the cache then reloads at
    #                                  every check.
    # * load                         — a Loaded with every rule and cohort.
    #                                  The cache calls it after `revision`.
    # * memberships(unit, unit_keys) — live (not removed) memberships for
    #                                  those keys of one unit, across every
    #                                  rule and cohort, in one read.
    # * ready?                       — whether the tables exist, for the
    #                                  health check. Return false when they
    #                                  are missing; raise when the store
    #                                  can't be reached, so the check can
    #                                  tell the two apart.
    #
    # Optionally, `warnings` returns strings for the health check (a
    # configuration that exposes unit keys, say).
    #
    # The exposure ledger (experiments, and flags declared `log_exposure:`)
    # is optional. A store without it answers `exposures?` false, and those
    # flags then serve as they did before the ledger: hashed every time,
    # recording nothing.
    #
    # * exposures?                  — whether the ledger can be read and
    #                                 written (its table exists).
    # * exposures(unit, unit_keys, rule_ids)
    #                               — every Exposure of those unit keys of
    #                                 one unit on those rules, any epoch, in
    #                                 one read.
    # * claim_exposures(rule_id:, epoch:, unit:, entries:, replace:)
    #                               — records `entries` (`[[unit_key,
    #                                 value], ...]`, unit keys unique) for one
    #                                 rule and epoch in one statement, and
    #                                 bumps the rule's exposure counts in the
    #                                 same statement (or savepoint). A unit
    #                                 that already has a row keeps it (the
    #                                 first writer wins), unless `replace`
    #                                 is true and its value differs, when the
    #                                 row takes the new value (a row's first
    #                                 exposure time, where the store keeps
    #                                 it, never moves). Returns `{ unit_key
    #                                 => value }` for the rows it wrote.
    # * exposure_scope(rule_id, epoch) — the rule's exposures in `epoch`
    #                                 (every epoch when nil), for readouts:
    #                                 an ActiveRecord relation, or an Array.
    # * count_exposures(rule_id, epoch:, since: nil, before: nil)
    #                               — `{ value => count }` of the rule's rows
    #                                 in `epoch`, exposed at or after `since`
    #                                 and before `before` when given: exact,
    #                                 from the ledger, not exposure_counts.
    # * exposures_by_epoch(rule_id) — `{ epoch => rows }` of the rule's rows
    #                                 in every epoch: exact, from the ledger.
    #                                 ClearRule reads it, with the rule
    #                                 locked, to refuse while any remain.
    # * weight_history(rule_id)     — the rule's weight history (see
    #                                 Rule#weight_periods), which `load`
    #                                 may leave out; [] without one.
    # * exposure_counts(keys)       — `{ key => { "epoch" => { value =>
    #                                 count } } }` for those rules.
    # * reconcile_exposures(keys)   — rebuilds those rules' counts (every
    #                                 rule when nil) from the ledger; returns
    #                                 `[[key, before, after], ...]` for the
    #                                 rules whose counts changed.
    # * after_rollback { }          — runs the block if the host transaction
    #                                 the last claim ran inside rolls back
    #                                 (so the claim is gone); never when it
    #                                 commits, or when there is none. A
    #                                 store without host transactions never
    #                                 runs it.
    # * purge_exposures(cutoffs)    — `cutoffs` is `{ key => Time }`: deletes
    #                                 each rule's exposures older than its
    #                                 time, only while the rule is stopped
    #                                 (checked under a lock), and rebuilds
    #                                 its counts. When it deletes any of the
    #                                 current epoch's rows, it marks that in
    #                                 the weight history (`{ "epoch",
    #                                 "purged_before" }`), where the store
    #                                 keeps one. Returns `{ key => deleted }`.
    # * first_seen_counts(rule_id:, epoch:, since:, before: nil)
    #                               — `{ value => units }` for the units whose
    #                                 first exposure in that epoch was at or
    #                                 after `since` (when given) and before
    #                                 `before` (when given): a row's
    #                                 first_exposed_at, which a later change
    #                                 of value never moves, by the value the
    #                                 row holds. Rows written before the
    #                                 first-seen migration have none, and
    #                                 aren't counted. nil when the store
    #                                 doesn't keep first exposures (optional;
    #                                 the default).
    # * import_exposures(rule_id:, epoch:, unit:, dry_run:) { |import| }
    #                               — copies exposures from elsewhere
    #                                 (Exposures::Import). With `dry_run`, the
    #                                 block only reads: no lock, no
    #                                 transaction, nothing written. Otherwise
    #                                 it runs in one transaction (a savepoint
    #                                 inside the host's) holding the rule
    #                                 row's lock, as claims take it first, so
    #                                 neither can deadlock the other; the
    #                                 rule's counts are rebuilt from the
    #                                 ledger if it inserted anything; and
    #                                 anything the block raises rolls it all
    #                                 back. Returns the block's value.
    #                                 `import` answers:
    #   * insert(rows)              — `rows` is `[[unit_key, value,
    #                                 exposed_at], ...]`, unit keys unique:
    #                                 inserts each unless the unit has a row
    #                                 (ON CONFLICT DO NOTHING), its
    #                                 first_exposed_at (where kept) its
    #                                 exposed_at, in one statement; in a dry
    #                                 run, one read and no insert. Returns
    #                                 `{ unit_key => [value, exposed_at,
    #                                 inserted] }`: the row each unit has (the
    #                                 one it already had), or the new one
    #                                 (that a dry run would insert).
    #   * count(after:)             — rows of the rule's epoch, exposed after
    #                                 `after` when given.
    #   * state                     — `[exposure_epoch, lock_version,
    #                                 weight_history]` of the rule, read under
    #                                 the lock when applying.
    #   * isolated { } / after_commit { }
    #                               — as a write's transaction (apply only),
    #                                 for the import's audit row.
    #
    # The write path (StandardFlags::Operations) calls `write`, which runs
    # its block in one transaction and yields a store-specific transaction
    # object with these methods. Anything the block raises rolls the whole
    # write back, and `write` must raise rather than return when the write
    # did not commit.
    #
    # * isolated { }                — runs the block in a savepoint; an error
    #                                 in it rolls back only the block, and is
    #                                 raised from here.
    # * after_commit { }            — runs the block once the write has
    #                                 committed (with the host's transaction,
    #                                 inside one), never after a rollback.
    # * lock_rule(key)              — the Rule for `key`, locked until the
    #                                 write ends, or nil.
    # * create_rule(key, salt:, hash_version:)
    #                               — creates a draft rule (or, if another
    #                                 writer just did, returns theirs), locked.
    #                                 Its lock_version starts at the store's
    #                                 current revision (0 only when there is
    #                                 none yet). A write moves a rule's
    #                                 lock_version by one and the revision by
    #                                 at least one, so a rule
    #                                 created again after ClearRule never takes
    #                                 a revision its key had before, and an
    #                                 `expected_revision` read before the clear
    #                                 can't match it. Read that revision once
    #                                 the rule's row is in place, so a clear of
    #                                 the same key that commits meanwhile is
    #                                 seen.
    # * created_rule?(key)          — whether this write's create_rule
    #                                 inserted the rule, rather than returning
    #                                 one a concurrent writer had just created.
    #                                 Optional: without it, a rule create_rule
    #                                 returns counts as this write's, so a
    #                                 concurrent writer's rule takes
    #                                 `expected_revision: 0` ("no stored rule").
    # * save_rule(rule, attributes) — updates the rule and returns it, with
    #                                 lock_version moved on by one.
    # * lock_cohort(key) / create_cohort(key, unit:, name:, description:) /
    #   save_cohort(cohort, attributes)
    #                               — the same for cohorts, except that
    #                                 create_cohort returns nil when the key
    #                                 is taken, even by a concurrent writer.
    # * lock_cohorts(keys)          — `{ key => Cohort }` for those that
    #                                 exist, locked in id order.
    # * rules_attached_to(cohort_key) — keys of rules that attach a cohort.
    # * count_removed_members(rule) — the rule's removed memberships (the
    #                                 history members_at reads), which still
    #                                 reference its row.
    # * delete_rule(rule, removed_members: false)
    #                               — deletes the locked rule's row (ClearRule),
    #                                 first deleting its removed memberships
    #                                 when `removed_members` is true; returns
    #                                 how many it deleted. The caller has
    #                                 checked that no live membership or
    #                                 exposure references the row; a store
    #                                 with foreign keys raises if one does.
    #                                 Optional: a store whose transaction
    #                                 lacks it can't take ClearRule.
    # * upsert_members(owner, unit:, unit_keys:, value:, expires_at:)
    #                               — adds live memberships to a Rule or
    #                                 Cohort. A live one whose value or expiry
    #                                 changes is versioned: marked removed,
    #                                 and a new row added (so members_at can
    #                                 read it back); an unchanged one is left
    #                                 alone. Returns { added:, updated: }.
    # * remove_members(owner, unit:, unit_keys:)
    #                               — sets removed_at on live ones; returns
    #                                 the number removed.
    # * count_members(owner, now: nil) — memberships not removed (and, with
    #                                 `now`, not expired).
    # * lock_revision / bump_revision — the state revision, locked; then
    #                                 moved to a number never used before (a
    #                                 sequence, so a rolled-back write's
    #                                 number is not reused) and returned.
    #                                 Both create the state row if it is
    #                                 missing. Call bump_revision through
    #                                 Runtime.bump_revision!.
    #
    # Maintenance, outside a write:
    #
    # * purge(before:)              — hard-deletes memberships removed or
    #                                 expired before `before`; returns counts.
    # * purgeable(before:)          — the same counts, deleting nothing.
    # * touch_evaluated(keys, before:)
    #                               — sets last_evaluated_at on those rules
    #                                 where it is unset or older than `before`,
    #                                 in one statement that never waits on a
    #                                 lock and changes nothing else on the
    #                                 rule; nil when it didn't run (and should
    #                                 be tried again).
    # * record_compat(stats)        — adds CompatStats (hits since the last
    #                                 write, the oldest version seen, the last
    #                                 hit) to standard_flags_compat_stats:
    #                                 hits add up, the oldest version and the
    #                                 latest hit win; nil when it didn't run.
    # * compat_stats(keys)          — the stored CompatStats for those flag
    #                                 keys (Strings; every key when nil),
    #                                 ordered by key and platform; nil when
    #                                 the store doesn't keep them.
    #
    # Operator reads (the MCP tools, the admin page, Restore), outside a
    # write. Each takes `rule:` (a flag key) or `cohort:` (a cohort key):
    #
    # * members(rule:|cohort:, offset:, limit:)
    #                               — a MemberPage of the owner's memberships
    #                                 that are not removed (expired ones
    #                                 included), oldest first, with
    #                                 created_at set; an empty page when the
    #                                 owner doesn't exist.
    # * members_at(at, rule:|cohort:)
    #                               — the owner's memberships as they were at
    #                                 `at`: created at or before it, not yet
    #                                 removed and not yet expired then. Needs
    #                                 the removed rows, so only as far back as
    #                                 `config.membership_retention`.
    #
    # Implementations: ActiveRecordStore (the default when runtime rules are
    # on) and MemoryStore (specs, and apps without a database).
    class Store
      def revision
        raise NotImplementedError, "#{self.class} must implement revision"
      end

      def load
        raise NotImplementedError, "#{self.class} must implement load"
      end

      def memberships(_unit, _unit_keys)
        raise NotImplementedError, "#{self.class} must implement memberships"
      end

      def ready?
        true
      end

      def write
        raise StoreError, "#{self.class} does not support writes"
      end

      def purge(before:) # rubocop:disable Lint/UnusedMethodArgument
        raise StoreError, "#{self.class} does not support purge"
      end

      def purgeable(before:) # rubocop:disable Lint/UnusedMethodArgument
        raise StoreError, "#{self.class} does not support purge"
      end

      def members(rule: nil, cohort: nil, offset: 0, limit: nil) # rubocop:disable Lint/UnusedMethodArgument
        raise StoreError, "#{self.class} does not support listing members"
      end

      def members_at(_at, rule: nil, cohort: nil) # rubocop:disable Lint/UnusedMethodArgument
        raise StoreError, "#{self.class} does not support reading past members"
      end

      # nil means "not done": a store that doesn't track evaluations.
      def touch_evaluated(_keys, before:) # rubocop:disable Lint/UnusedMethodArgument
        nil
      end

      # nil means "not done": a store that doesn't keep compat stats.
      def record_compat(_stats)
        nil
      end

      def compat_stats(_keys = nil)
        nil
      end

      def warnings
        []
      end

      def exposures?
        false
      end

      # Whether rules keep a description and a weight history (the
      # experiment columns). A store that answers false can't take
      # SetDescription, and keeps no weight history.
      def experiment_columns?
        false
      end

      def after_rollback
        nil
      end

      def exposures(_unit, _unit_keys, _rule_ids)
        raise StoreError, "#{self.class} does not keep exposures"
      end

      def claim_exposures(rule_id:, epoch:, unit:, entries:, replace:) # rubocop:disable Lint/UnusedMethodArgument
        raise StoreError, "#{self.class} does not keep exposures"
      end

      def exposure_counts(_keys)
        raise StoreError, "#{self.class} does not keep exposures"
      end

      def exposure_scope(_rule_id, _epoch)
        raise StoreError, "#{self.class} does not keep exposures"
      end

      def count_exposures(_rule_id, epoch:, since: nil, before: nil) # rubocop:disable Lint/UnusedMethodArgument
        raise StoreError, "#{self.class} does not keep exposures"
      end

      def exposures_by_epoch(_rule_id)
        raise StoreError, "#{self.class} does not keep exposures"
      end

      def weight_history(_rule_id)
        []
      end

      def reconcile_exposures(_keys = nil)
        raise StoreError, "#{self.class} does not keep exposures"
      end

      def purge_exposures(_cutoffs)
        raise StoreError, "#{self.class} does not keep exposures"
      end

      def first_seen_counts(rule_id:, epoch:, since:, before: nil) # rubocop:disable Lint/UnusedMethodArgument
        nil
      end

      def import_exposures(rule_id:, epoch:, unit:, dry_run:) # rubocop:disable Lint/UnusedMethodArgument
        raise StoreError, "#{self.class} does not keep exposures"
      end
    end
  end
end
