require "standard_flags/runtime/models"

module StandardFlags
  module Runtime
    # The default store when runtime rules are on: the four tables written by
    # `bin/rails g standard_flags:migrations`, read through the host's
    # ActiveRecord connection. Required (with ActiveRecord) only when runtime
    # rules are on and no other store is configured.
    #
    # Inside a host transaction each read runs in a savepoint, so a failed
    # read can't abort the host's transaction. Read errors are re-raised as
    # StoreError without the driver's message for membership reads, which
    # could quote a unit key.
    class ActiveRecordStore < Store
      TABLES = %w[standard_flags_rules standard_flags_cohorts standard_flags_memberships standard_flags_state].freeze
      RULE_COLUMNS = %i[
        id key status hash_version salt percentage_bps rollout_value variant_weights fallthrough_value
        stop_value conditions cohorts member_count lock_version full_since last_evaluated_at updated_at
      ].freeze
      # Read only once the exposures migration has added it.
      EPOCH_COLUMN = :exposure_epoch
      # Read (and written) only once the experiment columns migration has
      # added them. The weight history is read only for a locked rule (the
      # write path) and by `weight_history`, never by `load`: every process
      # loads every rule each refresh, and only readouts need it.
      EXPERIMENT_COLUMNS = %i[description weight_history].freeze
      EXPOSURE_COLUMNS = %i[rule_id epoch unit unit_key value exposed_at].freeze
      EXPOSURES_TABLE = "standard_flags_exposures".freeze
      FIRST_SEEN_COLUMN = :first_exposed_at
      # Seconds before a store that found no ledger looks again.
      RECHECK = 60
      # The counts of one rule's epoch, with $deltas (value, n) added:
      # "{epoch}" => { value => count }.
      BUMP_COUNTS = "exposure_counts || jsonb_build_object(%<epoch>s, " \
                    "COALESCE(exposure_counts -> %<epoch>s, '{}'::jsonb) || " \
                    "(SELECT jsonb_object_agg(d.value, COALESCE((exposure_counts -> %<epoch>s ->> d.value)::bigint, 0) + d.n) " \
                    "FROM deltas d))".freeze
      # Every epoch's counts rebuilt from the ledger, for the rule row `r`.
      RECOUNT = "COALESCE((SELECT jsonb_object_agg(per_epoch.epoch::text, per_epoch.counts) FROM " \
                "(SELECT e.epoch, jsonb_object_agg(e.value, e.n) AS counts FROM " \
                "(SELECT epoch, value, count(*) AS n FROM standard_flags_exposures " \
                "WHERE rule_id = standard_flags_rules.id GROUP BY epoch, value) e GROUP BY e.epoch) per_epoch), '{}'::jsonb)".freeze
      COHORT_COLUMNS = %i[id key name description unit member_count archived_at].freeze
      MEMBERSHIP_COLUMNS = %i[rule_id cohort_id unit unit_key value expires_at].freeze
      NEXT_REVISION = "nextval(pg_get_serial_sequence('standard_flags_state', 'revision'))".freeze
      BUMP_REVISION = "UPDATE standard_flags_state SET revision = #{NEXT_REVISION} RETURNING revision".freeze
      # Seeds the single row when it is missing (a database built from
      # schema.rb or structure.sql never ran the migration's insert). Runs
      # under LOCK_STATE, so two writers can't both insert one.
      SEED_STATE = "INSERT INTO standard_flags_state (revision) SELECT #{NEXT_REVISION} " \
                   "WHERE NOT EXISTS (SELECT 1 FROM standard_flags_state)".freeze
      LOCK_STATE = "LOCK TABLE standard_flags_state IN SHARE ROW EXCLUSIVE MODE".freeze
      # A new rule's first lock_version: the state revision, read without a
      # lock (0 when the state row is missing).
      SEED_LOCK_VERSION = "lock_version = COALESCE((SELECT MAX(revision) FROM standard_flags_state), 0)".freeze
      MEMBERSHIP_INSERT_COLUMNS = %i[rule_id cohort_id unit unit_key value expires_at created_at updated_at].freeze
      # Hits add up and the later hit wins. A row unused for longer than
      # CompatTracker::IDLE before this hit takes the new oldest version
      # (SET expressions read the row as it was). first_seen_at is never
      # updated.
      COMPAT_UPSERT = "hits = standard_flags_compat_stats.hits + EXCLUDED.hits, " \
                      "oldest_version = CASE WHEN standard_flags_compat_stats.last_hit_at < " \
                      "EXCLUDED.last_hit_at - make_interval(secs => #{Runtime::CompatTracker::IDLE}) " \
                      "THEN EXCLUDED.oldest_version ELSE standard_flags_compat_stats.oldest_version END, " \
                      "last_hit_at = GREATEST(standard_flags_compat_stats.last_hit_at, EXCLUDED.last_hit_at)".freeze

      # nil when standard_flags_state has no row yet: there is no revision,
      # and the cache reloads at every check until a write creates one.
      def revision
        read("revision check") { Models::State.pick(:revision) }
      end

      def load
        read("rule load") do
          columns = rule_columns
          Loaded.new(
            rules: Models::Rule.pluck(*columns).map { |row| Rule.build(**columns.zip(row).to_h) },
            cohorts: Models::Cohort.pluck(*COHORT_COLUMNS).map { |row| Cohort.build(**COHORT_COLUMNS.zip(row).to_h) }
          )
        end
      end

      def memberships(unit, unit_keys)
        read("membership lookup", quote: false) do
          Models::Membership.where(unit: unit.to_s, unit_key: unit_keys, removed_at: nil)
                            .pluck(*MEMBERSHIP_COLUMNS)
                            .map { |row| membership(row) }
        end
      end

      # Two queries (the owner's id, then the page) and a count. Unit keys
      # are read but never put into SQL text.
      def members(rule: nil, cohort: nil, offset: 0, limit: nil)
        read("member listing", quote: false) do
          scope = owner_scope(rule, cohort)
          next MemberPage.new(memberships: [], total: 0) unless scope

          live = scope.where(removed_at: nil)
          page = live.order(:created_at, :id).offset(offset)
          page = page.limit(limit) if limit
          MemberPage.new(memberships: page.pluck(*MEMBERSHIP_COLUMNS, :created_at).map { |row| membership(row) },
                         total: live.count)
        end
      end

      # Rows removed (or expired) since `at` are still here until purge, so
      # this reads the table as it was then.
      def members_at(at, rule: nil, cohort: nil)
        read("past member read", quote: false) do
          scope = owner_scope(rule, cohort)
          next [] unless scope

          scope.where(created_at: ..at)
               .where("removed_at IS NULL OR removed_at > ?", at)
               .where("expires_at IS NULL OR expires_at > ?", at)
               .order(:created_at, :id)
               .pluck(*MEMBERSHIP_COLUMNS, :created_at).map { |row| membership(row) }
        end
      end

      # false when a table is missing; raises (so the health check warns
      # instead of failing) when the database can't be reached.
      def ready?
        Models::Record.with_connection { |connection| TABLES.all? { |table| connection.data_source_exists?(table) } }
      rescue ::ActiveRecord::StatementInvalid => e
        raise unless e.cause&.class&.name == "PG::UndefinedTable"

        false
      end

      # Whether the exposures migration has run: its table and the rule's
      # epoch column both exist. Until then (an app that upgraded the gem
      # without migrating), experiments serve as they did before the ledger,
      # and the health check warns. A yes is kept for the life of the store;
      # a no is asked again after RECHECK seconds, so a process that booted
      # before the migration picks the ledger up without a restart (and
      # drops the rule model's cached columns, so rules load their epoch).
      def exposures?
        return true if @exposures
        return false if @exposures_checked_at && monotonic - @exposures_checked_at < RECHECK

        # The time is set only once the answer is known, so a thread asking
        # while another checks asks too, rather than reading a stale no.
        found = Models::Record.with_connection do |connection|
          connection.data_source_exists?(EXPOSURES_TABLE) && connection.column_exists?(:standard_flags_rules, EPOCH_COLUMN)
        end
        Models::Rule.reset_column_information if found && @exposures_checked_at
        @exposures_checked_at = monotonic
        @exposures = found
      rescue StandardError
        false
      end

      # Whether the experiment columns migration has run (the rule's
      # description and weight history). Asked again each time: it is one
      # schema-cache lookup.
      def experiment_columns?
        Models::Rule.column_names.include?("weight_history")
      rescue StandardError
        false
      end

      # Whether the ledger has first_exposed_at, which claims then write once
      # per row (and a change of value never moves). Kept and rechecked as
      # exposures? is.
      def first_seen?
        return true if @first_seen
        return false if @first_seen_checked_at && monotonic - @first_seen_checked_at < RECHECK

        found = Models::Record.with_connection do |connection|
          connection.data_source_exists?(EXPOSURES_TABLE) && connection.column_exists?(EXPOSURES_TABLE, FIRST_SEEN_COLUMN)
        end
        Models::Exposure.reset_column_information if found
        @first_seen_checked_at = monotonic
        @first_seen = found
      rescue StandardError
        false
      end

      def weight_history(rule_id)
        return [] unless experiment_columns?

        read("weight history") { Values.deep_freeze(Models::Rule.where(id: rule_id).pick(:weight_history) || []) }
      end

      def exposures(unit, unit_keys, rule_ids)
        read("exposure lookup", quote: false) do
          Models::Exposure.where(unit: unit.to_s, unit_key: unit_keys, rule_id: rule_ids)
                          .pluck(*EXPOSURE_COLUMNS)
                          .map { |row| Exposure.new(**EXPOSURE_COLUMNS.zip(row).to_h) }
        end
      end

      # Two statements in a savepoint (so a failure inside a host
      # transaction rolls back only the claim):
      #
      # 1. Lock the rule row. Every claimer on a rule then queues on the
      #    row it would lock anyway for the counts, before touching any
      #    exposure row, so claims can't deadlock on each other's index
      #    locks (two batches in different orders, or two host
      #    transactions each claiming the other's unit next). It also means
      #    the next statement's snapshot starts after any claim it waited
      #    for has committed, so a replaced row's prior value is current
      #    and the counts stay exact.
      # 2. Insert the claims (ON CONFLICT DO NOTHING, or DO UPDATE when
      #    `replace` and the value differs), then add what it wrote (less
      #    any value a replaced row had) to the rule's exposure_counts.
      #    Data-modifying CTEs all see one snapshot and always run to the
      #    end.
      #
      # Entries are claimed in unit key order. Unit keys are bound (and
      # named unit_key, so log filtering covers them), never inlined.
      def claim_exposures(rule_id:, epoch:, unit:, entries:, replace:)
        return {} if entries.empty?

        guard("exposure write") do
          Models::Record.transaction(requires_new: true) do
            Models::Record.with_connection do |connection|
              lock_rule_for_claim(connection, rule_id)
              sql, binds = claim_sql(rule_id, epoch, unit, entries.sort_by { |unit_key, _| unit_key.to_s }, replace)
              connection.exec_query(sql, "StandardFlags exposure claim", binds, prepare: false).rows.to_h
            end
          end
        end
      end

      # Registered on the host's transaction (the claim's own savepoint has
      # been released by now); outside one, ActiveRecord drops it. A block
      # that raises is reported, never raised into the rollback.
      def after_rollback(&block)
        Models::Record.current_transaction.after_rollback do
          block.call
        rescue StandardError => e
          warn "[standard_flags] exposure rollback cleanup failed: #{e.class}"
        end
      end

      def exposure_scope(rule_id, epoch)
        scope = Models::Exposure.where(rule_id: rule_id)
        epoch.nil? ? scope : scope.where(epoch: epoch)
      end

      def exposures_by_epoch(rule_id)
        read("exposure count", quote: false) { Models::Exposure.where(rule_id: rule_id).group(:epoch).count }
      end

      def count_exposures(rule_id, epoch:, since: nil, before: nil)
        read("exposure count", quote: false) do
          scope = Models::Exposure.where(rule_id: rule_id, epoch: epoch)
          scope = scope.where(exposed_at: since..) if since
          scope = scope.where(exposed_at: ...before) if before
          scope.group(:value).count
        end
      end

      # See Store#first_seen_counts. nil until the first-seen migration has
      # added the column (asked again after RECHECK seconds, as exposures?).
      def first_seen_counts(rule_id:, epoch:, since:, before: nil)
        return nil unless first_seen?

        read("first-seen exposure counts") do
          scope = Models::Exposure.where(rule_id: rule_id, epoch: epoch).where.not(first_exposed_at: nil)
          scope = scope.where(first_exposed_at: since..) if since
          scope = scope.where(first_exposed_at: ...before) if before
          scope.group(:value).count
        end
      end

      def exposure_counts(keys)
        read("exposure counts") do
          Models::Rule.where(key: keys.map(&:to_s)).pluck(:key, :exposure_counts).to_h do |key, counts|
            [ key.to_sym, Values.deep_freeze(counts || {}) ]
          end
        end
      end

      # Locks each rule (so no claim's counter bump lands between the read
      # and the rewrite), then rewrites its counts from the ledger.
      def reconcile_exposures(keys = nil)
        guard("exposure reconcile") do
          Models::Record.transaction(requires_new: true) do
            scope = Models::Rule.order(:key)
            scope = scope.where(key: keys.map(&:to_s)) if keys
            before = scope.lock.pluck(:id, :key, :exposure_counts)
            ids = before.map(&:first)
            Models::Rule.where(id: ids).update_all("exposure_counts = #{RECOUNT}")
            after = Models::Rule.where(id: ids).pluck(:id, :exposure_counts).to_h
            before.filter_map do |id, key, counts|
              [ key.to_sym, Values.deep_freeze(counts || {}), Values.deep_freeze(after[id] || {}) ] unless (counts || {}) == after[id]
            end
          end
        end
      end

      # Each rule in its own transaction, holding the rule row FOR UPDATE
      # from the start (so a Start, a claim or another purge waits for it;
      # a share lock upgraded for the recount would let two purges
      # deadlock), and only while it is stopped.
      def purge_exposures(cutoffs)
        guard("exposure purge") do
          cutoffs.each_with_object({}) do |(key, before), deleted|
            Models::Record.transaction(requires_new: true) do
              id, epoch = Models::Rule.where(key: key.to_s, status: "stopped").lock.pick(:id, EPOCH_COLUMN)
              next unless id

              rows = Models::Exposure.where(rule_id: id, exposed_at: ...before)
              mark_purge(id, epoch, before) if rows.where(epoch: epoch).exists?
              deleted[key.to_sym] = rows.delete_all
              Models::Rule.where(id: id).update_all("exposure_counts = #{RECOUNT}")
            end
          end
        end
      end

      # See Store#import_exposures. Errors from the database are raised as
      # StoreError naming only their class; anything else the block raises
      # is raised as it is, and rolls an apply back.
      def import_exposures(rule_id:, epoch:, unit:, dry_run:)
        return yield ImportCheck.new(self, rule_id, epoch) if dry_run

        result = nil
        Models::Record.transaction(requires_new: true) do
          guard("exposure import") { Models::Record.with_connection { |connection| lock_rule_for_claim(connection, rule_id) } }
          importer = Importer.new(self, rule_id, epoch, unit)
          result = yield importer
          guard("exposure import") { Models::Rule.where(id: rule_id).update_all("exposure_counts = #{RECOUNT}") } if importer.inserted.positive?
        end
        result
      end

      # What a dry run and an apply both read. @api private
      module ImportReads
        def count(after: nil)
          @store.send(:guard, "exposure import") do
            scope = Models::Exposure.where(rule_id: @rule_id, epoch: @epoch)
            scope = scope.where(Models::Exposure.arel_table[:exposed_at].gt(after)) if after
            scope.count
          end
        end

        def state
          @store.send(:guard, "exposure import") do
            columns = [ EPOCH_COLUMN, :lock_version ]
            columns << :weight_history if @store.experiment_columns?
            epoch, lock_version, history = Models::Rule.where(id: @rule_id).pick(*columns)
            [ epoch, lock_version, Values.deep_freeze(history || []) ]
          end
        end
      end

      # A dry run's reads: the rows the units have, no lock, nothing written.
      # @api private
      class ImportCheck
        include ImportReads

        def initialize(store, rule_id, epoch)
          @store = store
          @rule_id = rule_id
          @epoch = epoch
        end

        def insert(rows)
          return {} if rows.empty?

          found = @store.send(:guard, "exposure import") do
            Models::Exposure.where(rule_id: @rule_id, epoch: @epoch, unit_key: rows.map(&:first))
                            .pluck(:unit_key, :value, :exposed_at).to_h { |unit_key, value, at| [ unit_key, [ value, at, false ] ] }
          end
          rows.to_h { |unit_key, value, at| [ unit_key, found.fetch(unit_key) { [ value, at, true ] } ] }
        end
      end

      # An apply's writes, inside its locked transaction. @api private
      class Importer
        include ImportReads

        attr_reader :inserted

        def initialize(store, rule_id, epoch, unit)
          @store = store
          @rule_id = rule_id
          @epoch = epoch
          @unit = unit
          @inserted = 0
        end

        def insert(rows)
          return {} if rows.empty?

          @store.send(:guard, "exposure import") do
            sql, binds = @store.send(:import_sql, @rule_id, @epoch, @unit, rows)
            Models::Record.with_connection do |connection|
              connection.exec_query(sql, "StandardFlags exposure import", binds, prepare: false).cast_values.to_h do |unit_key, value, at, inserted|
                @inserted += 1 if inserted
                [ unit_key, [ value, at, inserted ] ]
              end
            end
          end
        end

        # For the audit row, as a write's transaction gives them.
        def isolated(&)
          Models::Record.transaction(requires_new: true, &)
        end

        def after_commit(&)
          Models::Record.current_transaction.after_commit(&)
        end
      end

      # With prepared statements off (common behind a transaction-mode
      # pooler), bind values are inlined into the SQL text, so unit keys reach
      # SQL logs, notification payloads and APM spans unfiltered.
      def warnings
        list = []
        unless prepared_statements?
          list << "prepared statements are off, so unit keys are inlined into membership and exposure lookup SQL " \
                  "(logs, APM spans); see the README's runtime rules privacy notes"
        end
        if state_row_missing?
          list << "standard_flags_state has no row (a database loaded from schema.rb skips the migration's " \
                  "insert); the next change creates it, and until then every check reloads the rules"
        end
        list
      end

      # One write (see Store), in a transaction, or a savepoint inside the
      # host's own transaction, so it commits or rolls back with it. Database
      # errors are re-raised as StoreError naming only the error class: a
      # driver message can quote a unit key.
      #
      # Its last statement is a `SELECT 1`. Postgres answers COMMIT on a
      # transaction that a swallowed error aborted with a silent ROLLBACK,
      # and ActiveRecord still runs after_commit callbacks; the check makes
      # that case raise here, so the write fails instead of reporting a
      # change that never committed.
      def write
        Models::Record.transaction(requires_new: true) do
          transaction = Transaction.new
          yield(transaction).tap { transaction.verify! }
        end
      rescue ::ActiveRecord::ActiveRecordError => e
        raise StoreError.new("write failed: #{e.class}", cause_class: e.class.name), cause: nil
      end

      # Locks the owners of expired memberships first (rules, then cohorts,
      # each by id, as every write does), then deletes and recounts. The
      # recount is a new statement after the locks, so it sees any
      # AddMembers that committed while purge waited.
      def purge(before:)
        guard("purge") do
          Models::Record.transaction(requires_new: true) do
            owners = expired_before(before).distinct.pluck(:rule_id, :cohort_id)
            rule_ids = Models::Rule.where(id: owners.filter_map(&:first).uniq).order(:id).lock.pluck(:id)
            cohort_ids = Models::Cohort.where(id: owners.filter_map(&:last).uniq).order(:id).lock.pluck(:id)
            removed = Models::Membership.where(removed_at: ...before).delete_all
            expired = expired_before(before).where(rule_id: rule_ids).or(expired_before(before).where(cohort_id: cohort_ids)).delete_all
            unless expired.zero?
              recount(Models::Rule, :rule_id, rule_ids)
              recount(Models::Cohort, :cohort_id, cohort_ids)
              Runtime.bump_revision!(Transaction.new)
            end
            { removed: removed, expired: expired }
          end
        end
      end

      def purgeable(before:)
        guard("purge count") do
          { removed: Models::Membership.where(removed_at: ...before).count, expired: expired_before(before).count }
        end
      end

      # One UPDATE that never waits: rows another write holds are skipped
      # (FOR UPDATE SKIP LOCKED), and it is skipped (nil) inside an open
      # transaction. The assignment is SQL, not a Hash, so ActiveRecord
      # leaves lock_version alone, and updated_at isn't touched: neither is
      # a change to the rule.
      def touch_evaluated(keys, before:)
        return nil if Models::Record.connection_pool.active_connection&.transaction_open?

        guard("evaluation tracking") do
          due = Models::Rule.where(key: keys.map(&:to_s))
                            .where("last_evaluated_at IS NULL OR last_evaluated_at < ?", before)
                            .lock("FOR UPDATE SKIP LOCKED").select(:id)
          Models::Record.with_connection do
            Models::Rule.where(id: due).update_all([ "last_evaluated_at = ?", Time.now.utc ])
          end
        end
      end

      # One upsert that adds the hits and keeps the later hit, then, for each
      # row whose oldest version may move down, a compare-and-set update
      # (versions compare as SemVer, which SQL can't). Skipped (nil) inside
      # an open transaction, like touch_evaluated.
      def record_compat(stats)
        return nil if Models::Record.connection_pool.active_connection&.transaction_open?
        return 0 if stats.empty?

        compat_table!
        guard("compat tracking") do
          Models::Record.with_connection do
            now = Time.now.utc
            rows = stats.map do |stat|
              { key: stat.key.to_s, platform: stat.platform, hits: stat.hits, oldest_version: stat.oldest_version,
                last_hit_at: stat.last_hit_at, first_seen_at: now }
            end
            Models::CompatStat.upsert_all(rows, unique_by: %i[key platform], on_duplicate: Arel.sql(COMPAT_UPSERT))
            stats.each { |stat| lower_oldest(stat) if stat.oldest_version }
          end
          stats.size
        end
      end

      def compat_stats(keys = nil)
        read("compat stats") do
          scope = Models::CompatStat.order(:key, :platform)
          scope = scope.where(key: keys) if keys
          scope.pluck(:key, :platform, :hits, :oldest_version, :last_hit_at, :first_seen_at).map do |key, platform, hits, oldest, last, first|
            CompatStat.new(key: key, platform: platform, hits: hits, oldest_version: oldest, last_hit_at: last, first_seen_at: first)
          end
        end
      end

      # One write's view of the tables. Rows are locked FOR UPDATE as they
      # are read, and held until the write ends.
      #
      # Every write takes its locks in one order: the owner row (a rule or a
      # cohort), then cohorts by id (lock_cohorts, one statement), then
      # memberships, then the state row last (lock_revision, bump_revision).
      # Purge locks the rules, then the cohorts, it is about to recount, each
      # by id, before touching a membership. A write only ever waits on a
      # row later in that order than every row it holds, so two of them
      # can't wait on each other: Start and AttachCohort (rule, then its
      # cohorts) against AddMembers on a cohort (that cohort, then its
      # memberships) or on a rule (that rule, then its memberships), and
      # purge against any of them.
      class Transaction
        def initialize
          @rules = {}
          @cohorts = {}
          @created = []
        end

        # Raises if a swallowed error aborted the transaction (see write).
        def verify!
          Models::Record.with_connection { |connection| connection.select_value("SELECT 1") }
        end

        # Runs the block in a savepoint: an error inside it, even one the
        # block swallowed, rolls back only the savepoint and is raised here.
        def isolated(&)
          Models::Record.transaction(requires_new: true, &)
        end

        # Runs the block once the write commits: at the end of `write`, or
        # when the host's own transaction commits. Never when it rolls back.
        def after_commit(&)
          Models::Record.current_transaction.after_commit(&)
        end

        def lock_rule(key)
          record = Models::Rule.lock.find_by(key: key.to_s)
          record && rule(@rules[record.key] = record)
        end

        # ON CONFLICT DO NOTHING, then the locking read: two writers creating
        # the same rule end up holding the one row in turn. lock_version
        # starts at the state revision, so a rule created again after a
        # clear never takes a revision the cleared one had.
        #
        # The seed is read by its own statement after the insert (a plain
        # read, so the state row is still locked last), never before it: a
        # clear of the same key that committed before the insert went in
        # (the insert waits on the unique index for one in flight) has then
        # committed its revision too, and a cleared rule's lock_version is
        # never above the state revision of the write that last saved it.
        def create_rule(key, salt:, hash_version:)
          inserted = Models::Rule.insert_all([ { key: key.to_s, salt: salt, hash_version: hash_version, status: "draft" } ],
                                             unique_by: :key, returning: :id)
          unless inserted.rows.empty?
            Models::Rule.where(id: inserted.rows.first.first).update_all(SEED_LOCK_VERSION)
            @created << key.to_s
          end
          lock_rule(key)
        end

        # Whether create_rule inserted the row, rather than finding one a
        # concurrent writer had just created.
        def created_rule?(key)
          @created.include?(key.to_s)
        end

        # lock_version is ActiveRecord's optimistic-locking column, so
        # update! moves it on by one.
        # The experiment columns (the weight history, a description) are
        # left out until their migration has added them; operations that
        # need one check `experiment_columns?` first. Any other attribute
        # the table lacks is an error.
        def save_rule(rule, attributes)
          record = @rules.fetch(rule.key.to_s)
          record.update!(attributes.reject { |name, _| EXPERIMENT_COLUMNS.include?(name) && !record.has_attribute?(name) }
                                   .merge(updated_at: Time.now.utc))
          rule(record)
        end

        def lock_cohort(key)
          record = Models::Cohort.lock.find_by(key: key.to_s)
          record && cohort(@cohorts[record.key] = record)
        end

        # One statement, locking in id order.
        def lock_cohorts(keys)
          return {} if keys.empty?

          Models::Cohort.where(key: keys.map(&:to_s).uniq).order(:id).lock.to_a.to_h do |record|
            [ record.key, cohort(@cohorts[record.key] = record) ]
          end
        end

        # nil when the key was taken, by an earlier cohort or a writer that
        # committed it while this one waited on the unique index.
        def create_cohort(key, unit:, name: nil, description: nil)
          inserted = Models::Cohort.insert_all([ { key: key.to_s, unit: unit.to_s, name: name, description: description } ],
                                               unique_by: :key, returning: :id)
          lock_cohort(key) unless inserted.rows.empty?
        end

        def save_cohort(cohort, attributes)
          record = @cohorts.fetch(cohort.key)
          record.update!(attributes.merge(updated_at: Time.now.utc))
          cohort(record)
        end

        def rules_attached_to(cohort_key)
          Models::Rule.where("cohorts @> ?", [ { cohort: cohort_key.to_s } ].to_json).order(:key).pluck(:key).map(&:to_sym)
        end

        def count_removed_members(rule)
          removed_members_of(rule).count
        end

        # One DELETE by id: the row is locked (lock_rule), so no
        # optimistic-lock check is needed. The foreign keys from memberships
        # and exposures refuse it if either still references the row.
        def delete_rule(rule, removed_members: false)
          deleted = removed_members ? removed_members_of(rule).delete_all : 0
          Models::Rule.where(id: rule.id).delete_all
          @rules.delete(rule.key.to_s)
          deleted
        end

        # A live membership whose value or expiry changes is versioned, not
        # edited: its row is marked removed and a new one inserted, so
        # members_at (Restore) reads the value it had at any time within the
        # retention. Re-adding it unchanged writes nothing.
        def upsert_members(owner, unit:, unit_keys:, value:, expires_at:)
          live = members_of(owner).where(unit: unit.to_s, unit_key: unit_keys)
          existing = live.pluck(:unit_key, :value, :expires_at)
          now = Time.now.utc
          changed = existing.reject { |_, current, until_at| current == value && until_at&.round(6) == expires_at&.round(6) }.map(&:first)
          live.where(unit_key: changed).update_all(removed_at: now, updated_at: now) unless changed.empty?
          fresh = unit_keys - existing.map(&:first)
          inserts = fresh + changed
          insert_members(owner, inserts, unit: unit.to_s, value: value, expires_at: expires_at, now: now) unless inserts.empty?
          recount(owner)
          { added: fresh.size, updated: existing.size }
        end

        def remove_members(owner, unit:, unit_keys:)
          now = Time.now.utc
          removed = members_of(owner).where(unit: unit.to_s, unit_key: unit_keys).update_all(removed_at: now, updated_at: now)
          recount(owner) unless removed.zero?
          removed
        end

        def count_members(owner, now: nil)
          scope = members_of(owner)
          scope = scope.where("expires_at IS NULL OR expires_at > ?", now) if now
          scope.count
        end

        # Creates the state row first when it is missing.
        def lock_revision
          locked = Models::State.lock.pick(:revision)
          return locked unless locked.nil?

          seed_state
          Models::State.lock.pick(:revision)
        end

        # The next value of the revision column's own sequence, never
        # revision + 1: a number taken by a write that rolls back is never
        # reused, so a process that saw the uncommitted rules under it
        # reloads at its next check. Creates the state row first when it is
        # missing, so a write never "succeeds" without moving the revision.
        def bump_revision
          seed_state unless Models::State.exists?
          bumped = Models::Record.with_connection { |connection| connection.select_value(BUMP_REVISION) }
          raise StoreError, "revision bump failed: standard_flags_state has no row" if bumped.nil?

          Integer(bumped)
        end

        private

        # Under a table lock (held to the end of the write, and taken only
        # when the row is missing), so concurrent writers insert one row.
        # Callers check for the row with a plain read first and take the lock
        # before any UPDATE of the table: a writer holding the UPDATE's lock
        # while waiting for this one would deadlock with another doing the
        # same.
        def seed_state
          Models::Record.with_connection do |connection|
            connection.execute(LOCK_STATE)
            connection.execute(SEED_STATE)
          end
        end

        # One INSERT with every value bound, never inlined: unit keys can be
        # phone numbers or emails, and SQL text reaches logs, notification
        # payloads and APM spans. The binds are named `unit_key` and so on,
        # so log filtering applies to them (Runtime.filter_unit_keys!). Not
        # prepared: each key count would be a new statement.
        def insert_members(owner, unit_keys, unit:, value:, expires_at:, now:)
          ids = owner.is_a?(Runtime::Rule) ? [ owner.id, nil ] : [ nil, owner.id ]
          width = MEMBERSHIP_INSERT_COLUMNS.size
          rows = unit_keys.each_index.map { |row| "(#{Array.new(width) { |i| "$#{(row * width) + i + 1}" }.join(', ')})" }
          binds = unit_keys.flat_map do |unit_key|
            MEMBERSHIP_INSERT_COLUMNS.zip([ *ids, unit, unit_key, value, expires_at, now, now ]).map do |column, bound|
              ::ActiveRecord::Relation::QueryAttribute.new(column.to_s, bound, Models::Membership.type_for_attribute(column))
            end
          end
          sql = "INSERT INTO standard_flags_memberships (#{MEMBERSHIP_INSERT_COLUMNS.join(', ')}) " \
                "VALUES #{rows.join(', ')} ON CONFLICT DO NOTHING"
          Models::Record.with_connection { |connection| connection.exec_query(sql, "StandardFlags membership insert", binds, prepare: false) }
        end

        def members_of(owner)
          Models::Membership.where(owner_column(owner) => owner.id, removed_at: nil)
        end

        def removed_members_of(rule)
          Models::Membership.where(rule_id: rule.id).where.not(removed_at: nil)
        end

        def owner_column(owner)
          owner.is_a?(Runtime::Rule) ? :rule_id : :cohort_id
        end

        # member_count counts memberships not removed, expired or not.
        def recount(owner)
          count = members_of(owner).count
          (owner.is_a?(Runtime::Rule) ? @rules.fetch(owner.key.to_s) : @cohorts.fetch(owner.key)).update_columns(member_count: count)
        end

        def rule(record)
          columns = (RULE_COLUMNS + [ EPOCH_COLUMN ] + EXPERIMENT_COLUMNS).select { |column| record.has_attribute?(column) }
          Runtime::Rule.build(**columns.to_h { |column| [ column, record.public_send(column) ] })
        end

        def cohort(record)
          Runtime::Cohort.build(**COHORT_COLUMNS.to_h { |column| [ column, record.public_send(column) ] })
        end
      end

      private

      def expired_before(before)
        Models::Membership.where(removed_at: nil).where(expires_at: ...before)
      end

      def recount(model, column, ids)
        return if ids.empty?

        owner = Models::Membership.arel_table[column].eq(model.arel_table[:id])
        count = Models::Membership.where(removed_at: nil).where(owner).select(Arel.star.count).to_sql
        model.where(id: ids.uniq).update_all("member_count = (#{count})")
      end

      # A clear error for an app that turned tracking on without running the
      # compat stats migration (upsert_all would complain about an index).
      def compat_table!
        exists = guard("compat tracking") { Models::CompatStat.table_exists? }
        return if exists

        raise StoreError.new("compat tracking failed: standard_flags_compat_stats is missing; run " \
                             "bin/rails g standard_flags:migrations and migrate", cause_class: "StandardFlags::MissingCompatTable")
      end

      # Versions only ever move down, so a lost race is retried a few times
      # and then left to the next flush's version, which is no newer.
      def lower_oldest(stat)
        row = Models::CompatStat.where(key: stat.key.to_s, platform: stat.platform)
        3.times do
          current = row.pick(:oldest_version)
          return if current == stat.oldest_version || CompatStats.older(current, stat.oldest_version) == current

          return if row.where(oldest_version: current).update_all(oldest_version: stat.oldest_version).positive?
        end
      end

      def guard(what)
        yield
      rescue StandardError => e
        raise StoreError.new("#{what} failed: #{e.class}", cause_class: e.class.name), cause: nil
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def rule_columns
        present = Models::Rule.column_names
        RULE_COLUMNS + [ EPOCH_COLUMN, :description ].select { |column| present.include?(column.to_s) }
      end

      # Appends the purge mark for `epoch` to the rule's weight history.
      def mark_purge(rule_id, epoch, before)
        return unless experiment_columns?

        mark = { "epoch" => epoch, "purged_before" => before.utc.iso8601(6) }
        Models::Rule.where(id: rule_id)
                    .update_all([ "weight_history = weight_history || jsonb_build_array(CAST(? AS jsonb))", JSON.generate(mark) ])
      end

      def lock_rule_for_claim(connection, rule_id)
        id_type = Models::Exposure.columns_hash.fetch("rule_id").sql_type
        bind = ::ActiveRecord::Relation::QueryAttribute.new("rule_id", rule_id, Models::Exposure.type_for_attribute(:rule_id))
        connection.exec_query("SELECT 1 FROM standard_flags_rules WHERE id = $1::#{id_type} FOR UPDATE",
                              "StandardFlags exposure lock", [ bind ], prepare: false)
      end

      # [sql, binds] for claim_exposures. $1 rule_id, $2 epoch, $3 unit,
      # $4 now, $5 epoch as the counts key, then unit_key and value per
      # entry.
      def claim_sql(rule_id, epoch, unit, entries, replace)
        id_type = Models::Exposure.columns_hash.fetch("rule_id").sql_type
        rows = entries.each_index.map { |i| "($#{6 + (2 * i)}::text, $#{7 + (2 * i)}::text)" }
        conflict = if replace
          "DO UPDATE SET value = EXCLUDED.value, exposed_at = EXCLUDED.exposed_at " \
            "WHERE standard_flags_exposures.value <> EXCLUDED.value"
        else
          "DO NOTHING"
        end
        # A new row's first_exposed_at is its exposed_at; a replaced row's is
        # left as it was, so it always says when the unit was first seen.
        first_column, first_value = first_seen? ? [ ", first_exposed_at", ", $4::timestamp" ] : [ "", "" ]
        sql = <<~SQL.squish
          WITH input (unit_key, value) AS (VALUES #{rows.join(', ')}),
          prior AS (
            SELECT unit_key, value FROM standard_flags_exposures
            WHERE rule_id = $1::#{id_type} AND epoch = $2::integer AND unit_key IN (SELECT unit_key FROM input)
          ),
          claimed AS (
            INSERT INTO standard_flags_exposures (rule_id, epoch, unit, unit_key, value, exposed_at#{first_column})
            SELECT $1::#{id_type}, $2::integer, $3::text, unit_key, value, $4::timestamp#{first_value} FROM input
            ON CONFLICT (rule_id, epoch, unit_key) #{conflict}
            RETURNING unit_key, value
          ),
          deltas AS (
            SELECT value, sum(n) AS n FROM (
              SELECT value, 1 AS n FROM claimed
              UNION ALL
              SELECT prior.value, -1 FROM prior JOIN claimed ON claimed.unit_key = prior.unit_key
            ) moves GROUP BY value
          ),
          counted AS (
            UPDATE standard_flags_rules SET exposure_counts = #{format(BUMP_COUNTS, epoch: '$5::text')}
            WHERE id = $1::#{id_type} AND EXISTS (SELECT 1 FROM deltas)
            RETURNING 1
          )
          SELECT unit_key, value FROM claimed
        SQL
        [ sql, claim_binds(rule_id, epoch, unit, entries) ]
      end

      # [sql, binds] for Importer#insert: the rows inserted unless the unit
      # has one, then, per input row, the row the unit now has. The join
      # reads the statement's snapshot, so a unit it inserted shows no
      # existing row and takes its input. $1 rule_id, $2 epoch, $3 unit,
      # then unit_key, value and exposed_at per row.
      def import_sql(rule_id, epoch, unit, rows)
        id_type = Models::Exposure.columns_hash.fetch("rule_id").sql_type
        values = rows.each_index.map { |i| "($#{4 + (3 * i)}::text, $#{5 + (3 * i)}::text, $#{6 + (3 * i)}::timestamp)" }
        first_column, first_value = first_seen? ? [ ", first_exposed_at", ", exposed_at" ] : [ "", "" ]
        sql = <<~SQL.squish
          WITH input (unit_key, value, exposed_at) AS (VALUES #{values.join(', ')}),
          inserted AS (
            INSERT INTO standard_flags_exposures (rule_id, epoch, unit, unit_key, value, exposed_at#{first_column})
            SELECT $1::#{id_type}, $2::integer, $3::text, unit_key, value, exposed_at#{first_value} FROM input
            ON CONFLICT (rule_id, epoch, unit_key) DO NOTHING
            RETURNING unit_key
          )
          SELECT input.unit_key, COALESCE(existing.value, input.value), COALESCE(existing.exposed_at, input.exposed_at),
                 inserted.unit_key IS NOT NULL
          FROM input
          LEFT JOIN inserted ON inserted.unit_key = input.unit_key
          LEFT JOIN standard_flags_exposures existing
            ON existing.rule_id = $1::#{id_type} AND existing.epoch = $2::integer AND existing.unit_key = input.unit_key
        SQL
        [ sql, import_binds(rule_id, epoch, unit, rows) ]
      end

      def import_binds(rule_id, epoch, unit, rows)
        bind = ->(name, value, type) { ::ActiveRecord::Relation::QueryAttribute.new(name, value, type) }
        exposure = Models::Exposure
        [
          bind.call("rule_id", rule_id, exposure.type_for_attribute(:rule_id)),
          bind.call("epoch", epoch, exposure.type_for_attribute(:epoch)),
          bind.call("unit", unit.to_s, exposure.type_for_attribute(:unit)),
          *rows.flat_map do |unit_key, value, exposed_at|
            [ bind.call("unit_key", unit_key.to_s, exposure.type_for_attribute(:unit_key)),
              bind.call("value", value.to_s, exposure.type_for_attribute(:value)),
              bind.call("exposed_at", exposed_at, exposure.type_for_attribute(:exposed_at)) ]
          end
        ]
      end

      def claim_binds(rule_id, epoch, unit, entries)
        bind = ->(name, value, type) { ::ActiveRecord::Relation::QueryAttribute.new(name, value, type) }
        exposure = Models::Exposure
        [
          bind.call("rule_id", rule_id, exposure.type_for_attribute(:rule_id)),
          bind.call("epoch", epoch, exposure.type_for_attribute(:epoch)),
          bind.call("unit", unit.to_s, exposure.type_for_attribute(:unit)),
          bind.call("exposed_at", Time.now.utc, exposure.type_for_attribute(:exposed_at)),
          bind.call("epoch_key", epoch.to_s, ::ActiveRecord::Type::String.new),
          *entries.flat_map do |unit_key, value|
            [ bind.call("unit_key", unit_key.to_s, exposure.type_for_attribute(:unit_key)),
              bind.call("value", value.to_s, exposure.type_for_attribute(:value)) ]
          end
        ]
      end

      def state_row_missing?
        Models::Record.with_connection { |connection| connection.data_source_exists?("standard_flags_state") } &&
          !Models::State.exists?
      rescue StandardError
        false
      end

      def prepared_statements?
        value = Models::Record.connection_db_config.configuration_hash.fetch(:prepared_statements, true)
        ::ActiveRecord::Type::Boolean.new.cast(value) != false
      end

      def membership(row)
        attributes = MEMBERSHIP_COLUMNS.zip(row).to_h
        attributes[:created_at] = row[MEMBERSHIP_COLUMNS.size] if row.size > MEMBERSHIP_COLUMNS.size
        Membership.new(**attributes, unit: attributes[:unit].to_sym)
      end

      # The memberships of one rule or cohort, or nil when it doesn't exist.
      def owner_scope(rule, cohort)
        raise ArgumentError, "pass exactly one of rule: or cohort:" unless rule.nil? ^ cohort.nil?

        id = rule ? Models::Rule.where(key: rule.to_s).pick(:id) : Models::Cohort.where(key: cohort.to_s).pick(:id)
        id && Models::Membership.where((rule ? :rule_id : :cohort_id) => id)
      end

      def read(what, quote: true, &)
        connection = Models::Record.connection_pool.active_connection
        connection&.transaction_open? ? Models::Record.transaction(requires_new: true, &) : yield
      rescue StandardError => e
        message = quote ? "#{what} failed: #{e.class}: #{e.message}" : "#{what} failed: #{e.class}"
        raise StoreError.new(message, cause_class: e.class.name), cause: nil
      end
    end
  end
end
