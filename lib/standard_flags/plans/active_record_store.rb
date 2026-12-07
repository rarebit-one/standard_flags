require "securerandom"
require "standard_flags/runtime/models"

module StandardFlags
  module Plans
    # standard_flags_plan_runs, from the plan runs migration. No
    # associations: every read is one explicit query.
    class PlanRunRecord < Runtime::Models::Record
      self.table_name = "standard_flags_plan_runs"
    end

    # The default plan store: standard_flags_plan_runs through the host's
    # ActiveRecord connection (see Store on MemoryStore for the contract).
    # A plan operation's write is one transaction, or a savepoint in the
    # host's, and the flag operations and app record writes it drives run
    # inside it, so a refused step rolls all of them back together.
    #
    # The tick's single-flight lock is a lease row in
    # standard_flags_plan_leases, taken and given back by one statement each
    # (no session state), so it holds behind a transaction-mode pooler such
    # as PgBouncer, where a session advisory lock and its unlock can land on
    # different server connections. A second tick, in any process, skips
    # instead of waiting. The lease expires after TICK_LEASE seconds of
    # database time, so a process that dies mid-tick blocks the next ticks
    # for at most that long; a tick that outlives it is reported when it
    # gives the lease back. Each transition is pinned to the revision it
    # read, so two ticks overlapping then can't both move a run.
    class ActiveRecordStore
      TABLE = "standard_flags_plan_runs".freeze
      COLUMNS = %i[id plan target_type target_key status stages bake_seconds min_sample stage_index stage_bps
                   stage_started_at halt_action halt_cause halt_reason halted_at completed_at cancelled_at started_by
                   last_checked_at last_error lock_version created_at].freeze
      TICK_LEASE = 15 * 60
      ACQUIRE = "INSERT INTO standard_flags_plan_leases (name, holder, expires_at) " \
                "VALUES ('tick', ?, now() + make_interval(secs => ?)) " \
                "ON CONFLICT (name) DO UPDATE SET holder = EXCLUDED.holder, expires_at = EXCLUDED.expires_at " \
                "WHERE standard_flags_plan_leases.expires_at <= now() RETURNING holder".freeze
      RELEASE = "UPDATE standard_flags_plan_leases SET expires_at = now() WHERE name = 'tick' AND holder = ?".freeze
      # Plain SQL: ActiveRecord's update_all would move lock_version on
      # (optimistic locking), and a heartbeat must never make a person's
      # expected_revision stale.
      TOUCH = "UPDATE standard_flags_plan_runs SET last_checked_at = ?, last_error = ? WHERE id = ?".freeze

      def ready?
        PlanRunRecord.with_connection { |connection| connection.data_source_exists?(TABLE) }
      rescue StandardError => e
        raise Runtime::StoreError.new("plan store check failed: #{e.class}", cause_class: e.class.name), cause: nil
      end

      def run(id)
        read("plan run read") { PlanRunRecord.where(id: id.to_s).pluck(*COLUMNS).map { |row| build(row) }.first }
      end

      def runs(statuses: nil, plan: nil, limit: 100)
        read("plan run list") do
          scope = PlanRunRecord.all
          scope = scope.where(status: Array(statuses).map(&:to_s)) if statuses
          scope = scope.where(plan: Array(plan).map(&:to_s)) if plan
          scope.order(created_at: :desc, id: :desc).limit(limit).pluck(*COLUMNS).map { |row| build(row) }
        end
      end

      # Ends with a `SELECT 1` for the same reason Runtime::ActiveRecordStore's
      # write does: a swallowed error must fail the write, not report a
      # change Postgres silently rolled back.
      def write
        PlanRunRecord.transaction(requires_new: true) do
          transaction = Transaction.new
          yield(transaction).tap { transaction.verify! }
        end
      rescue ::ActiveRecord::ActiveRecordError => e
        raise Runtime::StoreError.new("plan write failed: #{e.class}", cause_class: e.class.name), cause: nil
      end

      def touch_run(id, last_checked_at:, last_error:)
        read("plan run heartbeat") do
          PlanRunRecord.with_connection do |connection|
            connection.exec_update(PlanRunRecord.sanitize_sql_array([ TOUCH, last_checked_at, last_error, id.to_s ]))
          end
        end
      end

      def single_flight
        holder = SecureRandom.uuid
        acquired = read("plan tick lease") { statement(ACQUIRE, holder, TICK_LEASE) }
        return :busy unless acquired

        begin
          yield
        ensure
          release(holder)
        end
      end

      def self.build(row)
        Run.build(**COLUMNS.zip(row).to_h)
      end

      # One write; see Store on MemoryStore.
      class Transaction
        def initialize
          @records = {}
        end

        def verify!
          PlanRunRecord.with_connection { |connection| connection.select_value("SELECT 1") }
        end

        def isolated(&)
          PlanRunRecord.transaction(requires_new: true, &)
        end

        def after_commit(&)
          PlanRunRecord.current_transaction.after_commit(&)
        end

        def lock_run(id)
          record = PlanRunRecord.lock.find_by(id: id.to_s)
          record && run(record)
        end

        def active_run(type, key)
          record = PlanRunRecord.lock.find_by(target_type: type.to_s, target_key: key.to_s, status: ACTIVE_STATUSES)
          record && run(record)
        end

        # In a savepoint, so a unique violation (another active run on the
        # target, even one committed a moment ago) leaves the transaction
        # usable and answers nil.
        def create_run(attributes)
          record = PlanRunRecord.transaction(requires_new: true) { PlanRunRecord.create!(attributes) }
          run(record)
        rescue ::ActiveRecord::RecordNotUnique
          nil
        end

        def save_run(run, attributes)
          record = @records.fetch(run.id) { PlanRunRecord.lock.find(run.id) }
          record.update!(attributes)
          run(record)
        end

        private

        def run(record)
          @records[record.id.to_s] = record
          Run.build(**COLUMNS.to_h { |name| [ name, record[name] ] })
        end
      end

      private

      def statement(sql, *binds)
        PlanRunRecord.with_connection { |connection| connection.select_value(PlanRunRecord.sanitize_sql_array([ sql, *binds ])) }
      end

      # Gives the lease back. Nothing to give back means the tick ran past its
      # lease and another may have started, which is worth knowing.
      def release(holder)
        released = PlanRunRecord.with_connection do |connection|
          connection.exec_update(PlanRunRecord.sanitize_sql_array([ RELEASE, holder ]))
        end
        return if released.positive?

        Reporting.report(Error.new("a plan tick outlived its #{TICK_LEASE}s lease; another tick may have run alongside it"))
      rescue StandardError => e
        Reporting.report(Error.new("a plan tick could not give its lease back (#{e.class}); it expires within #{TICK_LEASE}s"))
      end

      def build(row)
        self.class.build(row)
      end

      def read(what)
        connection = PlanRunRecord.connection_pool.active_connection
        connection&.transaction_open? ? PlanRunRecord.transaction(requires_new: true) { yield } : yield
      rescue StandardError => e
        raise Runtime::StoreError.new("#{what} failed: #{e.class}", cause_class: e.class.name), cause: nil
      end
    end
  end
end
