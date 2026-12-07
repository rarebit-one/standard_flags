require "digest"
require "json"
require "time"

module StandardFlags
  module Exposures
    # Copies an existing exposure ledger (an experiment that ran elsewhere)
    # into a flag's current epoch, and verifies the copy:
    #
    #   bin/rails flags:import_exposures SOURCE=hero_ledger            # dry run: imports, reports, rolls back
    #   bin/rails flags:import_exposures SOURCE=hero_ledger APPLY=1    # keeps it
    #   bin/rails flags:import_exposures SOURCE=hero_ledger SINCE=2026-12-01T00:00:00Z APPLY=1   # rows newer than a cutoff
    #
    # The source is named with `config.exposure_source`. Each row is
    # inserted unless the unit already has one (INSERT … ON CONFLICT DO
    # NOTHING), in batches of `batch_size` rows per statement, keeping the
    # source's exposed_at as the row's exposed_at and first_exposed_at. So
    # importing again inserts nothing, and a delta import (`since:`) only
    # adds what is new. The whole import is one transaction holding the
    # rule row's lock (claims on the flag wait for it, a dry run's too); a
    # dry run, or a source that raises, rolls it back.
    #
    # The report never shows a unit key. It gives:
    #
    # * rows read, inserted, already present (the same row), conflicting (the
    #   unit has a different row), duplicated in the source, and rejected
    #   (a blank unit key, a value the flag doesn't declare, no exposed_at),
    #   with the rejected listed by exposed_at and value;
    # * counts per value of the source and of the rows the ledger holds for
    #   the same units, through `config.count_filter` (when it suppresses a
    #   cell, the totals are left out too);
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
    # the rake task exits 1 otherwise. Both sides' rows are held in memory
    # to sort them (one short string per row).
    class Import
      BATCH = 1_000
      MAX_BATCH = 10_000
      LISTED = 20
      COLUMNS = %i[unit_key value exposed_at].freeze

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
        :source_counts, :ledger_counts, :source_digest, :ledger_digest, :ledger_rows, :checked, :mismatches,
        :before_history, :listed, :unchecked
      ) do
        def verified?
          source_digest == ledger_digest && rejected.zero?
        end

        # Ledger rows in the epoch (after the cutoff) that no source row
        # matched: claims made in the gem, for instance.
        def ledger_only
          ledger_rows - ledger_counts.values.sum
        end

        def render
          Exposures::Import.render(self)
        end
      end

      def self.call(source, since: nil, apply: false, batch_size: BATCH, registry: StandardFlags.registry)
        new(source, since: since, apply: apply, batch_size: batch_size, registry: registry).call
      end

      def initialize(source, since:, apply:, batch_size:, registry:)
        @source = resolve(source)
        @since = since && time(since)
        @apply = apply
        @batch_size = batch_size
        @registry = registry
        raise ArgumentError, "since: #{since.inspect} is not a time" if since && @since.nil?
        raise ArgumentError, "batch_size must be an Integer from 1 to #{MAX_BATCH}" unless batch_size.is_a?(Integer) && batch_size.between?(1, MAX_BATCH)
      end

      def call
        @definition = @registry[@source.key] || raise(ArgumentError, "unknown flag :#{@source.key}")
        raise ArgumentError, ":#{@source.key} records no exposures" unless @definition.logs_exposures?
        raise ArgumentError, "the store keeps no exposure ledger; run bin/rails g standard_flags:migrations and migrate" unless Runtime.exposures?

        @rule = Runtime.store.load.rules.find { |rule| rule.key == @source.key } ||
                raise(ArgumentError, "no stored rule for :#{@source.key}; create it first (Operations::ImportExperiment)")
        @rule = Exposures.with_history(@rule)
        reset
        Runtime.store.import_exposures(rule_id: @rule.id, epoch: @rule.exposure_epoch, unit: @definition.unit, dry_run: !@apply) do |import|
          each_batch { |rows| import_batch(import, rows) }
          @ledger_rows = import.count(after: @since)
        end
        report
      end

      private

      def resolve(source)
        return source if source.is_a?(Source)

        StandardFlags.config.exposure_sources.fetch(source.to_s) do
          raise ArgumentError, "no exposure source #{source.to_s.inspect}; add it with config.exposure_source"
        end
      end

      def reset
        @counts = Hash.new(0)
        @source_lines = []
        @seen = {} # unit key => the ledger's row for it, as a digest line
        @source_counts = Hash.new(0)
        @ledger_counts = Hash.new(0)
        @listed = []
        @mismatches = 0
        @before_history = 0
        @checked = 0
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

      def import_batch(import, rows)
        pending = {}
        valid = rows.filter_map do |unit_key, value, exposed_at|
          row = normalize(unit_key, value, exposed_at)
          next unless row

          @source_lines << line(*row)
          @source_counts[row[1]] += 1
          check(*row)
          if @seen.key?(row[0]) || pending.key?(row[0])
            @counts[:duplicates] += 1
          else
            pending[row[0]] = row
          end
          row
        end
        stored = import.insert(pending.values)
        pending.each do |unit_key, row|
          value, at, inserted = stored.fetch(unit_key)
          at = microseconds(at)
          @seen[unit_key] = line(unit_key, value, at)
          @ledger_counts[value] += 1
          outcome = if inserted then :inserted
          elsif [ value, at ] == row.drop(1) then :present
          else :conflicting
          end
          @counts[outcome] += 1
        end
        valid
      end

      # `[unit_key, wire value, exposed_at]`, or nil (listed as rejected).
      # Rows at or before a delta cutoff are skipped, and not counted as read.
      def normalize(unit_key, value, exposed_at)
        at = time(exposed_at)
        return if at && @since && at <= @since

        @counts[:read] += 1
        return reject(at, value, :no_exposed_at) unless at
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

      def unchecked_reason
        if !@definition.experiment? then "a #{@definition.kind} also records units outside its split"
        elsif !@rule.percentage_bps.nil? then "the rule has a percentage"
        elsif @rule.weights.empty? then "the rule has no variant weights"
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
        Report.new(
          key: @source.key, source: @source.name, epoch: @rule.exposure_epoch, dry_run: !@apply, since: @since,
          read: @counts[:read], inserted: @counts[:inserted], present: @counts[:present], conflicting: @counts[:conflicting],
          duplicates: @counts[:duplicates], rejected: @counts[:rejected],
          source_counts: @source_counts.sort.to_h, ledger_counts: @ledger_counts.sort.to_h,
          source_digest: digest(@source_lines), ledger_digest: digest(@seen.values), ledger_rows: @ledger_rows,
          checked: @checked, mismatches: @mismatches, before_history: @before_history,
          listed: @listed.sort_by { |entry| [ entry.reason.to_s, entry.exposed_at ] }, unchecked: @unchecked
        )
      end

      class << self
        # The text `flags:import_exposures` prints.
        def render(report)
          values = (report.source_counts.keys | report.ledger_counts.keys).sort
          filled = [ report.source_counts, report.ledger_counts ].map { |counts| values.to_h { |v| [ v, counts.fetch(v, 0) ] } }
          shown = Exposures.filter_tables(report.key, filled)
          [
            header(report),
            *totals(report, shown[:suppressed]),
            "counts (source / ledger):",
            *values.map { |value| "  #{value}: #{cell(shown[:tables][0][value])} / #{cell(shown[:tables][1][value])}" },
            "sha256 source: #{report.source_digest}",
            "sha256 ledger: #{report.ledger_digest}",
            report.verified? ? "verified: the ledger holds exactly the source's rows" : "NOT verified: #{problems(report).join('; ')}",
            assignment(report, shown[:suppressed]),
            *report.listed.map { |entry| listing(entry) }
          ].compact.join("\n")
        end

        def header(report)
          mode = report.dry_run ? "dry run, rolled back" : "applied"
          cutoff = report.since ? ", rows after #{report.since.iso8601(6)}" : ""
          "import of #{report.source} into :#{report.key} epoch #{report.epoch} (#{mode}#{cutoff})"
        end

        def totals(report, suppressed)
          return [ "totals hidden: config.count_filter suppressed a count" ] if suppressed

          [ "rows: #{report.read} read, #{report.inserted} inserted, #{report.present} already present, " \
            "#{report.conflicting} conflicting, #{report.duplicates} duplicated, #{report.rejected} rejected",
            "ledger: #{report.ledger_rows} rows in the epoch#{report.since ? ' after the cutoff' : ''}, " \
            "#{report.ledger_only} not from this source" ]
        end

        def problems(report)
          list = []
          list << "the digests differ" if report.source_digest != report.ledger_digest
          list << "#{report.rejected} rows rejected" if report.rejected.positive?
          list << "#{report.conflicting} units hold a different row" if report.conflicting.positive?
          list << "#{report.duplicates} units appear more than once" if report.duplicates.positive?
          list
        end

        def assignment(report, suppressed)
          return "assignment: not checked (#{report.unchecked})" if report.unchecked
          return "assignment: checked; counts hidden" if suppressed

          "assignment: #{report.checked} rows checked against the rule's buckets and weight history: " \
            "#{report.mismatches} hold another value, #{report.before_history} exposed before its first period"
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
