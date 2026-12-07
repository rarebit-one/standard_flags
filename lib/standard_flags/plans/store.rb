require "monitor"

module StandardFlags
  module Plans
    # Where plan runs live. The plan operations call `write`, which runs its
    # block in one transaction (inside the host's, when there is one) and
    # yields a transaction object with:
    #
    # * isolated { }          — the block in a savepoint (Operations::Audit
    #                           writes its row in one);
    # * after_commit { }      — the block once the write commits, never
    #                           after a rollback;
    # * lock_run(id)          — the Run, locked until the write ends, or nil;
    # * active_run(type, key) — the target's running or halted Run, locked,
    #                           or nil;
    # * create_run(attributes) — a new Run, or nil when the target already
    #                           has an active one (even a concurrent
    #                           writer's);
    # * save_run(run, attributes) — the Run updated, its lock_version moved
    #                           on by one.
    #
    # Reads, outside a write: `run(id)`, `runs(statuses:, plan:, limit:)`
    # (newest first; `plan:` takes a name or a list) and `ready?`.
    #
    # The tick also calls:
    #
    # * touch_run(id, last_checked_at:, last_error:) — records the tick's
    #   look at a run in one statement, leaving lock_version alone, so it
    #   never makes a person's `expected_revision` stale;
    # * single_flight { } — runs the block only if no other tick holds the
    #   store's tick lock, and returns :busy otherwise.
    #
    # Implementations: ActiveRecordStore (standard_flags_plan_runs, through
    # the host's connection) and MemoryStore (specs, and apps whose runtime
    # rules live in a Runtime::MemoryStore).
    class MemoryStore
      def initialize
        @mutex = Monitor.new
        @tick = Mutex.new
        @runs = {}
        @next_id = 0
        @pending = nil
      end

      def ready?
        true
      end

      def run(id)
        @mutex.synchronize { @runs[id.to_s] }
      end

      def runs(statuses: nil, plan: nil, limit: 100)
        @mutex.synchronize do
          list = @runs.values
          list = list.select { |run| Array(statuses).map(&:to_s).include?(run.status) } if statuses
          list = list.select { |run| Array(plan).map(&:to_s).include?(run.plan) } if plan
          list.sort_by { |run| -run.id.to_i }.first(limit)
        end
      end

      def touch_run(id, last_checked_at:, last_error:)
        @mutex.synchronize do
          run = @runs[id.to_s]
          @runs[run.id] = run.with(last_checked_at: last_checked_at, last_error: last_error) if run
        end
      end

      def write
        committed = nil
        value = @mutex.synchronize do
          outermost = @pending.nil?
          @pending ||= []
          begin
            isolate { yield Transaction.new(self) }.tap { committed = @pending if outermost }
          ensure
            @pending = nil if outermost
          end
        end
        committed&.each(&:call)
        value
      end

      def single_flight
        return :busy unless @tick.try_lock

        begin
          yield
        ensure
          @tick.unlock
        end
      end

      # One write; methods are documented on the class.
      class Transaction
        def initialize(store)
          @store = store
        end

        %i[lock_run active_run create_run save_run].each do |name|
          define_method(name) { |*args| @store.__send__(:"tx_#{name}", *args) }
        end

        def isolated(&)
          @store.__send__(:isolate, &)
        end

        def after_commit(&block)
          @store.__send__(:tx_after_commit, block)
        end
      end

      private

      def isolate
        saved = [ @runs.dup, @next_id, @pending.size ]
        yield
      rescue Exception # rubocop:disable Lint/RescueException -- any raise rolls the block back, then re-raises
        @runs, @next_id, pending = saved
        @pending.slice!(pending..)
        raise
      end

      def tx_after_commit(block)
        @pending << block
      end

      def tx_lock_run(id)
        @runs[id.to_s]
      end

      def tx_active_run(type, key)
        @runs.values.find { |run| run.active? && run.target_type == type.to_s && run.target_key == key.to_s }
      end

      def tx_create_run(attributes)
        return nil if tx_active_run(attributes[:target_type], attributes[:target_key])

        now = Plans.now
        id = (@next_id += 1).to_s
        @runs[id] = Run.build(**attributes, id: id, lock_version: 0, created_at: now)
      end

      def tx_save_run(run, attributes)
        @runs[run.id] = run.with(**attributes, lock_version: run.lock_version + 1)
      end
    end
  end
end
