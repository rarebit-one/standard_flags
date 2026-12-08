module StandardFlags
  module Operations
    # Deletes a flag's stored rule entirely, so the flag serves from code
    # again: its static rule, else its default. Pause and Stop keep a rule
    # (a paused one still holds its settings, a stopped one serves its stop
    # value); ClearRule is how a flag gets back to having no runtime rule at
    # all, say after a test left an inert one behind.
    #
    #   ClearRule.call(:new_checkout, actor:, reason: "left over from a test", expected_revision: 4)
    #   ClearRule.call(:new_checkout, actor:, reason: "...", dry_run: true)   # checks only
    #
    # It locks the rule row as every rule write does, and in the same write
    # refuses:
    #
    # * a flag with no stored rule (:invalid), ENV-pinned flags and stale
    #   revisions, as every operation does. A flag whose static rule takes
    #   precedence can be cleared (its stored rule never serves anyway), and
    #   so can a key the registry tombstones or no longer declares: the
    #   orphan rules `flags:stale` reports, which no other operation may
    #   touch. Authorisation still asks about the key.
    # * a flag a running or halted rollout plan targets (:plan_active):
    #   cancel the plan (CancelPlan) first.
    # * a rule with exposures in the ledger, in any epoch (:invalid). They
    #   are an experiment's readout (or a `log_exposure:` flag's record), and
    #   a rule created again would hash those units afresh. Stop it instead;
    #   once stopped, an exposure purge (`config.exposure_retention`,
    #   `flags:exposures:purge`) can delete them, and the rule can be
    #   cleared after that.
    # * a rule with live members, expired ones included (:invalid): remove
    #   them with RemoveMembers first.
    # * a rule with removed members (:invalid): the history Restore reads
    #   memberships back from, kept for `config.membership_retention` and
    #   then deleted by the membership purge (`flags:purge`, PurgeJob). Pass
    #   `purge_membership_history: true` to delete those rows in the same
    #   write instead; the audit row records how many. A Restore to a time
    #   before the clear then can't put those memberships back.
    #
    # The audit row (`standard_flags.flag.cleared`) carries the whole rule
    # as it was in `before` (its audit state plus its weight history) and
    # `after: nil`, with `cleared_revision` (the rule's last revision) and
    # `removed_members` (removed memberships deleted; counts only, never a
    # unit key). Restore treats it as "no stored rule": to a time after the
    # clear, it clears a rule created since; to a time before, it creates
    # the rule again from that time's audited state, with its salt and hash
    # version (so units bucket as they did) and its description, in
    # exposure epoch 1 and with no weight history (it describes exposures
    # that were purged before the clear).
    #
    # After a clear, the next write creates a new rule, whose revisions start
    # at the store's revision (above every one the cleared rule had), so a
    # revision read before the clear never matches it. `expected_revision:
    # 0` ("no stored rule") is what creates it again.
    #
    # `dry_run: true` takes the same lock and makes every check, then
    # changes nothing: no delete, no revision bump, no audit row, and
    # `config.validate_write` is not asked. Its Result's value has
    # `dry_run: true`, `cleared:` (the rule that would be cleared, as a real
    # clear returns it), `rule:` (the same rule, as it stands, since nothing
    # changed), its `revision` and `removed_members`.
    #
    # A StartPlan that commits between the plan check and this write's
    # commit isn't seen, as for Restart; its own ramp waits on the rule
    # row's lock and then creates the rule again, which is harmless.
    class ClearRule < Base
      shadowed_ok true
      tombstone_ok true
      undeclared_ok true
      arguments optional: %i[dry_run purge_membership_history]

      private

      def event = Events::FLAG_EVENTS[:cleared]

      def run
        dry_run = flag_arg(:dry_run)
        purge = flag_arg(:purge_membership_history)
        @rule = tx.lock_rule(@key)
        raise Failure.new(:invalid, ":#{@key} has no stored rule; it already serves from code") unless @rule

        check_revision!(@rule.lock_version)
        check_store!
        plan_guard!
        exposures_guard!
        removed = members_guard!(purge)
        before = @rule.audit_state.merge(weight_history: @rule.weight_history)
        if dry_run
          return { key: @key, dry_run: true, rule: before, cleared: before, revision: @rule.lock_version, removed_members: removed }
        end

        deleted = tx.delete_rule(@rule, removed_members: purge)
        store_revision = Runtime.bump_revision!(tx)
        details = { cleared_revision: @rule.lock_version, removed_members: deleted }
        publish(event, { key: @key.to_s, before: before, after: nil, revision: nil, store_revision: store_revision, **details })
        { key: @key, rule: nil, cleared: before, revision: nil, store_revision: store_revision, **details }
      end

      def flag_arg(name)
        value = arg(name)
        raise Failure.new(:invalid, "#{name} must be true or false") unless [ true, false, nil ].include?(value)

        value == true
      end

      def check_store!
        return if tx.respond_to?(:delete_rule)

        raise Failure.new(:invalid, "the store can't delete rules (#{Runtime.store.class} has no delete_rule)")
      end

      # Read inside the write, as Restart's guard is. When the plan runs
      # can't be read, the clear fails (:store_error).
      def plan_guard!
        run = Plans.active_flag_run(@key, registry: registry)
        return unless run

        raise Failure.new(:plan_active, "plan :#{run.plan} (run #{run.id}) is #{run.status} on #{run.target_label}; " \
                                        "cancel the plan (CancelPlan) before clearing its target's rule")
      end

      # Claims lock the rule row first, so none lands between this check and
      # the delete. Asks the store itself (not Runtime.exposures?, which
      # reads a failure as "no ledger"), so a store that can't say fails the
      # clear (:store_error).
      def exposures_guard!
        return unless Runtime.store.exposures?

        epochs = Runtime.store.exposures_by_epoch(@rule.id).select { |_, rows| rows.positive? }
        return if epochs.empty?

        listed = epochs.sort.map { |epoch, rows| "#{rows} in epoch #{epoch}" }.join(", ")
        current = epochs.key?(@rule.exposure_epoch) ? " (the current epoch's are an experiment's readout)" : ""
        raise Failure.new(:invalid, ":#{@key} has exposures in the ledger (#{listed})#{current}; clearing would lose them, " \
                                    "and a rule created again would hash those units afresh. Stop it instead, or purge " \
                                    "its exposures once stopped (config.exposure_retention, flags:exposures:purge) and clear then")
      end

      # Returns the number of removed memberships (history) the clear
      # deletes, or would delete.
      def members_guard!(purge)
        live = tx.count_members(@rule)
        if live.positive?
          raise Failure.new(:invalid, ":#{@key} has #{live} member(s), expired ones included; remove them with " \
                                      "RemoveMembers before clearing its rule")
        end

        removed = tx.count_removed_members(@rule)
        return removed if removed.zero? || purge

        raise Failure.new(:invalid, ":#{@key} keeps #{removed} removed membership(s), the history a Restore reads members " \
                                    "back from (config.membership_retention). Clear it once the membership purge has " \
                                    "deleted them, or pass purge_membership_history: true to delete them now (a Restore " \
                                    "to before the clear then can't put those members back)")
      end
    end
  end
end
