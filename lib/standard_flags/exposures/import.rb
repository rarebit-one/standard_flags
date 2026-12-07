require "digest"
require "json"
require "time"

module StandardFlags
  module Exposures
    # Copies an existing exposure ledger (an experiment that ran elsewhere)
    # into a flag's current epoch, and verifies the copy:
    #
    #   bin/rails flags:import_exposures SOURCE=hero_ledger                     # dry run: verifies, writes nothing
    #   bin/rails flags:import_exposures SOURCE=hero_ledger APPLY=1 REASON=...  # copies, audited
    #   bin/rails flags:import_exposures SOURCE=hero_ledger SINCE=2026-12-01T00:00:00Z APPLY=1 REASON=...   # rows newer than a cutoff
    #
    # The source is named with `config.exposure_source`. It runs in two
    # steps:
    #
    # 1. The whole source is read (in batches of `batch_size`), checked and
    #    staged in memory, with no lock held.
    # 2. A dry run (the default) then reads the ledger's rows for the staged
    #    units, a batch per query, taking no lock and writing nothing, and
    #    reports what applying would do ("would insert"). `apply: true`
    #    instead takes the rule row's lock (as claims take it first, so
    #    neither can deadlock the other), checks that the rule hasn't changed
    #    since step 1 (Changed otherwise), inserts each staged row unless the
    #    unit already has one (INSERT … ON CONFLICT DO NOTHING, one statement
    #    per batch), keeping the source's exposed_at as the row's exposed_at
    #    and first_exposed_at, writes an audit row
    #    (`standard_flags.flag.exposures_imported`), rebuilds the rule's
    #    counts if it inserted anything, and commits, all in one
    #    transaction. Claims on the flag wait for that step only, not for the
    #    source. Anything raised rolls it back.
    #
    # Applying is refused (PlanActive) while a running or halted rollout
    # plan targets the flag: imported rows keep their exposed_at as
    # first_exposed_at, so rows exposed during the plan's stage would land
    # in its evidence. Cancel the plan (CancelPlan) first. A dry run reports
    # the plan (`plan`) and writes nothing.
    #
    # So importing again inserts nothing, and a delta import (`since:`)
    # only adds what is new. Rows a retention purge deleted (exposed before
    # the epoch's latest purge mark) are never brought back: they are
    # rejected.
    #
    # The report never shows a unit key. It gives:
    #
    # * rows read, inserted (or that would be), already present (the same
    #   row), conflicting (the unit has a different row, never
    #   overwritten), duplicated in the source, and rejected (a blank unit
    #   key, a value the flag doesn't declare, no exposed_at or one in the
    #   future, or one a purge deleted), the rejected listed by exposed_at
    #   and value;
    # * counts per value of the source and of the rows the ledger holds (or
    #   would hold) for the same units, through `config.count_filter`. When
    #   it suppresses a cell, the totals, the assignment counts and every
    #   listing are left out too, so none of them gives a hidden cell back;
    # * a SHA-256 of each side: the rows as JSON arrays
    #   `["unit_key","value","2026-11-04T04:13:02.123456Z"]` (exposed_at in
    #   UTC to the microsecond), sorted bytewise, each ending in "\n". Equal
    #   digests mean the ledger holds exactly the source's rows. An app can
    #   compute the source's digest on its own side the same way;
    # * the rows whose value isn't what the rule assigns (hash version 1 or
    #   2, with its salt) under the weights in force at their exposed_at,
    #   from the rule's weight history, and those exposed before its first
    #   period. They are imported (the unit was served that value, and keeps
    #   it); the report lists them by exposed_at and value.
    #
    # `verified?` is true when the digests match and nothing was rejected;
    # the rake task exits 1 otherwise. Memory: the staged rows and both
    # sides' digest lines are held to sort them, up to about 0.9 KB per row
    # measured (see the README for ledgers of millions of rows).
    class Import
      BATCH = 1_000
      MAX_BATCH = 10_000
      LISTED = 20
      # Seconds an exposed_at may lie ahead of this process's clock.
      FUTURE_SKEW = 300
      COLUMNS = %i[unit_key value exposed_at].freeze
      EVENT = "#{Events::NAMESPACE}.flag.exposures_imported".freeze

      # The rule changed (an operation, a fresh restart, a purge) between
      # reading the source and taking the rule's lock to apply it.
      class Changed < StandardFlags::Error; end

      # A running or halted rollout plan targets the flag.
      class PlanActive < StandardFlags::Error; end

      # A named source (config.exposure_source). @api private
      Source = Data.define(:name, :key, :columns, :rows) do
        def self.build(name:, key:, columns:, rows:)
          columns = columns.to_h.transform_keys(&:to_sym)
          unknown = columns.keys - COLUMNS
          raise ArgumentError, "columns: takes #{COLUMNS.join(', ')}, not #{unknown.join(', ')}" unless unknown.empty?

          columns = COLUMNS.to_h { |name| [ name, columns.fetch(name, name).to_s ] }
          columns.each_value do |column|
            raise ArgumentError, "column #{column.inspect} is not a plain identifier" unless column.match?(Bucket::COLUMN_FORMAT)
          end
          new(name: name.to_s, key: key.to_sym, columns: columns.freeze, rows: rows)
        end
      end

      # One listed row: when, the value it holds, and (for a mismatch) the
      # value the rule assigns. Never the unit key.
      Listed = Data.define(:exposed_at, :value, :expected, :reason)

      Report = Data.define(
        :key, :source, :epoch, :dry_run, :since, :read, :inserted, :present, :conflicting, :duplicates, :rejected,
        :source_counts, :ledger_counts, :source_digest, :ledger_digest, :ledger_rows, :ledger_only, :checked, :mismatches,
        :before_history, :listed, :unchecked, :plan
      ) do
        def verified?
          source_digest == ledger_digest && rejected.zero?
        end

        def render
          Exposures::Import.render(self)
        end
      end

      def self.call(source, since: nil, apply: false, batch_size: BATCH, actor: nil, reason: nil, registry: StandardFlags.registry)
        new(source, since: since, apply: apply, batch_size: batch_size, actor: actor, reason: reason, registry: registry).call
      end

      def initialize(source, since:, apply:, batch_size:, actor:, reason:, registry:)
        @source = resolve(source)
        @since = since && time(since)
        @apply = apply
        @batch_size = batch_size
        @actor = actor || StandardFlags.config.actor_resolver&.call || Actor.system("import")
        @reason = reason
        @registry = registry
        raise ArgumentError, "since: #{since.inspect} is not a time" if since && @since.nil?
        raise ArgumentError, "batch_size must be an Integer from 1 to #{MAX_BATCH}" unless batch_size.is_a?(Integer) && batch_size.between?(1, MAX_BATCH)
        raise ArgumentError, "applying an import needs a reason (it is written to the audit log)" if apply && !reason.to_s.strip.length.positive?
      end

      def call
        @definition = @registry[@source.key] || raise(ArgumentError, "unknown flag :#{@source.key}")
        raise ArgumentError, ":#{@source.key} records no exposures" unless @definition.logs_exposures?
        raise ArgumentError, "the store keeps no exposure ledger; run bin/rails g standard_flags:migrations and migrate" unless Runtime.exposures?

        authorize! if @apply
        @rule = Runtime.store.load.rules.find { |rule| rule.key == @source.key } ||
                raise(ArgumentError, "no stored rule for :#{@source.key}; create it first (Operations::ImportExperiment)")
        @rule = Exposures.with_history(@rule)
        reset
        each_batch { |rows| stage(rows) }
        copy
        report
      end

      private

      def resolve(source)
        return source if source.is_a?(Source)

        StandardFlags.config.exposure_sources.fetch(source.to_s) do
          raise ArgumentError, "no exposure source #{source.to_s.inspect}; add it with config.exposure_source"
        end
      end

      # As every operation is: "flags:write" on the flag, through
      # config.authorize.
      def authorize!
        allowed = begin
          StandardFlags.config.authorize.call(@actor, "flags:write", @source.key)
        rescue StandardError => e
          Reporting.report(e, operation: "import_exposures", flag: @source.key.to_s)
          false
        end
        raise ArgumentError, "#{Actor.label(@actor)} may not flags:write #{@source.key.inspect}" unless allowed
      end

      def reset
        @now = Time.now.utc
        @counts = Hash.new(0)
        @staged = {} # unit key => [unit_key, value, exposed_at], the source's first row for it
        @source_lines = []
        @ledger_lines = []
        @source_counts = Hash.new(0)
        @ledger_counts = Hash.new(0)
        @listed = []
        @mismatches = 0
        @before_history = 0
        @checked = 0
        @matched = 0
        @purged_before = @rule.purged_before
        @checker = assignment_checker
      end

      # Yields `[[unit_key, value, exposed_at], ...]` per batch, as read.
      def each_batch(&)
        rows = @source.rows.arity.zero? ? @source.rows.call : @source.rows.call(@since)
        if rows.respond_to?(:in_batches) && rows.respond_to?(:pluck)
          relation_batches(rows, &)
        else
          enum = rows.respond_to?(:each_slice) ? rows : rows.to_enum(:each)
          enum.each_slice(@batch_size) { |slice| yield slice.map { |row| fields(row) } }
        end
      end

      def relation_batches(relation)
        attributes = COLUMNS.map { |name| attribute(relation, @source.columns[name]) }
        relation = relation.where(attributes.last.gt(@since)) if @since
        relation.in_batches(of: @batch_size) { |batch| yield batch.pluck(*attributes) }
      end

      # A column of the relation's table, or ("table.column") of a table it
      # joins, typed through the connection.
      def attribute(relation, column)
        table, name = column.include?(".") ? column.split(".", 2) : [ nil, column ]
        return relation.arel_table[name] if table.nil? || table == relation.table_name

        Arel::Table.new(table, type_caster: ActiveRecord::TypeCaster::Connection.new(relation.klass, table))[name]
      end

      def fields(row)
        case row
        when Array then row.first(3)
        when Hash then COLUMNS.map { |name| row.key?(name) ? row[name] : row[name.to_s] }
        else COLUMNS.map { |name| row.public_send(name) }
        end
      end

      # Step 1, per batch: check each row and keep the first for each unit.
      def stage(rows)
        rows.each do |unit_key, value, exposed_at|
          row = normalize(unit_key, value, exposed_at)
          next unless row

          @source_lines << line(*row)
          @source_counts[row[1]] += 1
          check(*row)
          if @staged.key?(row[0])
            @counts[:duplicates] += 1
          else
            @staged[row[0]] = row
          end
        end
      end

      # Step 2: the dry run's reads, or the locked write.
      def copy
        Runtime.store.import_exposures(rule_id: @rule.id, epoch: @rule.exposure_epoch, unit: @definition.unit, dry_run: !@apply) do |import|
          unchanged!(import.state) if @apply
          plan!
          @staged.values.each_slice(@batch_size) { |rows| record(rows, import.insert(rows)) }
          @ledger_rows = import.count(after: @since)
          audit(import) if @apply
        end
      end

      # The rule as it was read before step 1, or Changed.
      def unchanged!(state)
        return if state == [ @rule.exposure_epoch, @rule.lock_version, Array(@rule.weight_history) ]

        raise Changed, ":#{@source.key} changed while the source was read (an operation, a fresh restart or a purge); run the import again"
      end

      # Read under the rule's lock when applying, which a plan's own steps
      # take too.
      def plan!
        run = Plans.active_flag_run(@source.key, registry: @registry)
        @plan = "plan :#{run.plan} (run #{run.id}) is #{run.status} on #{run.target_label}" if run
        return unless @plan && @apply

        raise PlanActive, "#{@plan}; imported rows exposed during its stage would count as its evidence, so cancel the " \
                          "plan (CancelPlan) first"
      end

      def record(rows, stored)
        rows.each do |unit_key, value, at|
          stored_value, stored_at, inserted = stored.fetch(unit_key)
          stored_at = microseconds(stored_at)
          @ledger_lines << line(unit_key, stored_value, stored_at)
          @ledger_counts[stored_value] += 1
          outcome = if inserted then :inserted
          elsif [ stored_value, stored_at ] == [ value, at ] then :present
          else :conflicting
          end
          @counts[outcome] += 1
          # A row the ledger holds now, in the window `count` counts.
          @matched += 1 if (@apply || !inserted) && (@since.nil? || stored_at > @since)
        end
      end

      # The audit row: totals and digests, never a unit key or a count per
      # value. Announced once the write commits.
      def audit(import)
        payload = { actor: @actor.is_a?(Actor) ? nil : @actor, actor_label: Actor.label(@actor), reason: @reason,
                    key: @source.key.to_s, **audit_details }
        published = Operations::Audit.record(import, EVENT, payload)
        import.after_commit do
          Operations::Audit.announce(EVENT, payload, published: published)
          Reporting.instrument(:exposures_imported, audit_details.except(:source_digest, :ledger_digest))
        end
      end

      def audit_details
        report.to_h.slice(:source, :epoch, :read, :inserted, :present, :conflicting, :duplicates, :rejected,
                          :source_digest, :ledger_digest)
              .merge(key: @source.key.to_s, since: @since&.iso8601(6), verified: report.verified?)
      end

      # `[unit_key, wire value, exposed_at]`, or nil (listed as rejected).
      # Rows at or before a delta cutoff are skipped, and not counted as read.
      def normalize(unit_key, value, exposed_at)
        at = time(exposed_at)
        return if at && @since && at <= @since

        @counts[:read] += 1
        return reject(at, value, :no_exposed_at) unless at
        return reject(at, value, :future_exposed_at) if at > @now + FUTURE_SKEW
        return reject(at, value, :purged) if @purged_before && at < @purged_before
        return reject(at, value, :blank_unit_key) if unit_key.nil? || unit_key.to_s.strip.empty?

        wire = Runtime.wire(value)
        return reject(at, value, :undeclared_value) if wire.nil? || @definition.value_from_wire(wire).equal?(Parser::INVALID)

        [ unit_key.to_s, wire, at ]
      end

      def reject(at, value, reason)
        @counts[:rejected] += 1
        @listed << Listed.new(exposed_at: at, value: value.to_s, expected: nil, reason: reason) if listed(reason) < LISTED
        nil
      end

      def listed(reason)
        @listed.count { |entry| entry.reason == reason }
      end

      # Times to the microsecond, as the ledger keeps them, in UTC.
      def time(value)
        time = value.is_a?(String) ? Time.iso8601(value) : value
        time.respond_to?(:to_time) ? microseconds(time.to_time) : nil
      rescue ArgumentError
        nil
      end

      def microseconds(time)
        time.utc.floor(6)
      end

      def line(unit_key, value, at)
        "#{JSON.generate([ unit_key, value, at.iso8601(6) ])}\n"
      end

      def digest(lines)
        sha = Digest::SHA256.new
        lines.sort.each { |text| sha << text }
        sha.hexdigest
      end

      # -- the assignment check -----------------------------------------------

      # A lambda giving the value the rule assigns a unit key at a time
      # (:before_history before the first period), or nil when the rule's
      # values can't be recomputed (`unchecked` then says why).
      def assignment_checker
        @unchecked = unchecked_reason
        return nil if @unchecked

        periods = Exposures.weight_periods(@rule, @rule.exposure_epoch).map do |period|
          [ period[:since], period[:weights].to_h { |value, weight| [ @definition.value_from_wire(value), weight ] } ]
        end
        order = @definition.allowed_values
        lambda do |unit_key, at|
          _, weights = periods.reverse.find { |since, _| since <= at }
          next :before_history unless weights

          Runtime.wire(Bucket.layout(bucket(unit_key), weights, order))
        end
      end

      # Only a plain split can be recomputed from the key alone: no
      # percentage, conditions, segments, members or cohorts, a known hash
      # version, and a history whose every period has a start.
      def unchecked_reason
        if !@definition.experiment? then "a #{@definition.kind} also records units outside its split"
        elsif !Bucket::VERSIONS.include?(@rule.hash_version) then "hash version #{@rule.hash_version} is unknown"
        elsif !@rule.percentage_bps.nil? then "the rule has a percentage"
        elsif @rule.weights.empty? then "the rule has no variant weights"
        elsif !@rule.conditions.to_h.empty? then "the rule has conditions or segments"
        elsif @rule.cohorts.any? || @rule.member_count.to_i.positive? then "the rule has members or cohorts"
        elsif Exposures.weight_periods(@rule, @rule.exposure_epoch).any? { |period| !period[:known] }
          "the rule's weight history has a period with no start"
        end
      end

      def bucket(unit_key)
        @rule.hash_version == 1 ? Bucket.v1(@rule.salt, unit_key) : Bucket.v2("variant", @rule.salt, unit_key)
      end

      def check(unit_key, value, at)
        return unless @checker

        @checked += 1
        expected = @checker.call(unit_key, at)
        if expected == :before_history
          @before_history += 1
          @listed << Listed.new(exposed_at: at, value: value, expected: nil, reason: :before_history) if listed(:before_history) < LISTED
        elsif expected != value
          @mismatches += 1
          @listed << Listed.new(exposed_at: at, value: value, expected: expected, reason: :mismatch) if listed(:mismatch) < LISTED
        end
      end

      def report
        @report ||= Report.new(
          key: @source.key, source: @source.name, epoch: @rule.exposure_epoch, dry_run: !@apply, since: @since,
          read: @counts[:read], inserted: @counts[:inserted], present: @counts[:present], conflicting: @counts[:conflicting],
          duplicates: @counts[:duplicates], rejected: @counts[:rejected],
          source_counts: @source_counts.sort.to_h, ledger_counts: @ledger_counts.sort.to_h,
          source_digest: digest(@source_lines), ledger_digest: digest(@ledger_lines), ledger_rows: @ledger_rows,
          ledger_only: @ledger_rows - @matched, checked: @checked, mismatches: @mismatches, before_history: @before_history,
          listed: @listed.sort_by { |entry| [ entry.reason.to_s, entry.exposed_at || Time.at(0) ] }, unchecked: @unchecked,
          plan: @plan
        )
      end

      class << self
        # The text `flags:import_exposures` prints. When config.count_filter
        # suppresses a cell, everything that could give it back (the totals,
        # the assignment counts, the counts in the problems, every listing)
        # is left out.
        def render(report)
          values = (report.source_counts.keys | report.ledger_counts.keys).sort
          filled = [ report.source_counts, report.ledger_counts ].map { |counts| values.to_h { |v| [ v, counts.fetch(v, 0) ] } }
          shown = Exposures.filter_tables(report.key, filled)
          hidden = shown[:suppressed]
          [
            header(report),
            *totals(report, hidden),
            "counts (source / ledger):",
            *values.map { |value| "  #{value}: #{cell(shown[:tables][0][value])} / #{cell(shown[:tables][1][value])}" },
            "sha256 source: #{report.source_digest}",
            "sha256 ledger: #{report.ledger_digest}",
            report.verified? ? "verified: the ledger #{report.dry_run ? 'would hold' : 'holds'} exactly the source's rows" : "NOT verified: #{problems(report, hidden).join('; ')}",
            assignment(report, hidden),
            ("#{report.plan}; applying is refused until it is cancelled (CancelPlan)" if report.plan),
            *(hidden ? listings_hidden(report) : report.listed.map { |entry| listing(entry) })
          ].compact.join("\n")
        end

        def header(report)
          mode = report.dry_run ? "dry run, nothing written" : "applied"
          cutoff = report.since ? ", rows after #{report.since.iso8601(6)}" : ""
          "import of #{report.source} into :#{report.key} epoch #{report.epoch} (#{mode}#{cutoff})"
        end

        def totals(report, hidden)
          return [ "totals hidden: config.count_filter suppressed a count" ] if hidden

          inserted = report.dry_run ? "would insert #{report.inserted}" : "#{report.inserted} inserted"
          [ "rows: #{report.read} read, #{inserted}, #{report.present} already present, " \
            "#{report.conflicting} conflicting, #{report.duplicates} duplicated, #{report.rejected} rejected",
            "ledger: #{report.ledger_rows} rows in the epoch#{report.since ? ' after the cutoff' : ''}#{report.dry_run ? ' now' : ''}, " \
            "#{report.ledger_only} not from this source" ]
        end

        # With the counts left out when a cell is hidden.
        def problems(report, hidden)
          counted = ->(count, text) { hidden ? text : "#{count} #{text}" }
          list = []
          list << "the digests differ" if report.source_digest != report.ledger_digest
          list << counted.call(report.rejected, "rows rejected") if report.rejected.positive?
          list << counted.call(report.conflicting, "units hold a different row") if report.conflicting.positive?
          list << counted.call(report.duplicates, "units appear more than once") if report.duplicates.positive?
          list
        end

        def assignment(report, hidden)
          return "assignment: not checked (#{report.unchecked})" if report.unchecked
          return "assignment: checked; counts hidden" if hidden

          "assignment: #{report.checked} rows checked against the rule's buckets and weight history: " \
            "#{report.mismatches} hold another value, #{report.before_history} exposed before its first period"
        end

        def listings_hidden(report)
          report.listed.empty? ? [] : [ "listings hidden: config.count_filter suppressed a count" ]
        end

        def listing(entry)
          at = entry.exposed_at&.iso8601(6) || "no exposed_at"
          case entry.reason
          when :mismatch then "  mismatch: #{at} holds #{entry.value}, the rule assigns #{entry.expected}"
          when :before_history then "  before the first period: #{at} holds #{entry.value}"
          else "  rejected (#{entry.reason.to_s.tr('_', ' ')}): #{at} value #{entry.value.inspect}"
          end
        end

        def cell(count)
          count.nil? ? "suppressed" : count.to_s
        end
      end
    end
  end
end
