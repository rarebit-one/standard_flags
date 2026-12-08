require "json"

module StandardFlags
  # Reads the write path's history back out of standard_audit's audit_logs
  # table, through its query API (StandardAudit::AuditLog). Used by Restore
  # (a rule's state at a past time) and the admin page (recent changes).
  # Only usable when the host has loaded standard_audit.
  class AuditTrail
    # The audit rows that carry a rule's full after-state.
    RULE_EVENTS = (Events::FLAG_EVENTS.values + Events::COHORT_EVENTS.values_at(:attached, :detached)).freeze
    CLEARED_EVENT = Events::FLAG_EVENTS[:cleared]

    # A rule's state in rule_states when it was cleared (ClearRule) and not
    # created again: no stored rule.
    CLEARED = :cleared

    def self.available?
      defined?(::StandardAudit::AuditLog) ? true : false
    end

    def initialize(log = ::StandardAudit::AuditLog)
      @log = log
    end

    # `{ key Symbol => after-state Hash (String keys), or CLEARED }` for
    # every rule with an audit row at or before `at`: the after-state of the
    # row with the highest revision (lock_version), so rows that share a
    # timestamp still order correctly.
    #
    # A ClearRule row (`standard_flags.flag.cleared`, `after: nil`) ends the
    # rule: rows from before the clear (a lower store_revision, which never
    # goes back) are left out, since a rule created again under 0.7.0
    # started from lock_version 0 and they would outrank it (one created
    # since starts above the store revision), and a rule cleared and not
    # created again by `at` is CLEARED, "no stored rule then".
    def rule_states(at)
      rows = @log.where(event_type: RULE_EVENTS).where(occurred_at: ..at).reverse_chronological.pluck(:event_type, :metadata)
      rows = rows.filter_map do |event, metadata|
        metadata = parse(metadata)
        [ event, metadata["key"].to_sym, metadata ] if metadata["key"]
      end
      cleared = rows.each_with_object({}) do |(event, key, metadata), found|
        found[key] = [ found[key] || -1, metadata["store_revision"].to_i ].max if event == CLEARED_EVENT
      end
      rows.each_with_object({}) do |(_, key, metadata), states|
        next if cleared.key?(key) && metadata["store_revision"].to_i <= cleared[key]

        after = metadata["after"]
        next unless after.is_a?(Hash)

        current = states[key]
        states[key] = after if current.nil? || after["lock_version"].to_i > current["lock_version"].to_i
      end.then { |states| cleared.keys.to_h { |key| [ key, CLEARED ] }.merge(states) }
    end

    # `{ key Symbol => [[occurred_at, count], ...] }`, oldest first: the
    # clears after `after` that deleted removed memberships
    # (`purge_membership_history: true`). Restore notes them, since the
    # members a rule had at `after` can't be read back once that history is
    # gone.
    def purged_by_clears(after)
      rows = @log.where(event_type: CLEARED_EVENT).where(occurred_at: after..).reverse_chronological.pluck(:occurred_at, :metadata)
      rows.reverse.each_with_object({}) do |(occurred_at, metadata), found|
        metadata = parse(metadata)
        count = metadata["removed_members"].to_i
        next unless occurred_at > after && count.positive? && metadata["key"]

        (found[metadata["key"].to_sym] ||= []) << [ occurred_at, count ]
      end
    end

    # The newest `limit` rows about one flag, as the admin page shows them:
    # event, time, actor label, reason and revision. Never a unit key (the
    # rows hold none). Matches on the metadata's key, a Postgres JSON read.
    def entries(key, limit: 20)
      @log.where(event_type: Events.auditable).where("metadata->>'key' = ?", key.to_s)
          .reverse_chronological.limit(limit).pluck(:event_type, :occurred_at, :metadata).map do |event, occurred_at, metadata|
        metadata = parse(metadata)
        { event: event, occurred_at: occurred_at&.utc&.iso8601, actor: metadata["actor_label"],
          reason: metadata["reason"], revision: metadata["revision"] }
      end
    end

    private

    def parse(metadata)
      metadata = JSON.parse(metadata) if metadata.is_a?(String)
      metadata.is_a?(Hash) ? metadata.transform_keys(&:to_s) : {}
    end
  end
end
