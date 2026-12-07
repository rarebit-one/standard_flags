require "spec_helper"
require "json"

# Exposures::Import on Postgres, from an ActiveRecord relation over an app's
# own ledger table: batched inserts, the transaction a dry run rolls back,
# the rule lock live claims queue on, and a large-batch sanity check.
RSpec.describe "exposure import on Postgres", :db, registry: OperationHelpers::REGISTRY do
  let(:models) { StandardFlags::Runtime::Models }
  let(:fixture) { JSON.parse(File.read(File.expand_path("../fixtures/exposure_import/ledger.json", __dir__))) }
  let(:rows) { fixture["rows"] }
  let(:expected) { fixture["expected"] }
  let(:legacy) do
    Class.new(ActiveRecord::Base) do
      self.table_name = "legacy_hero_exposures"
      def self.name = "LegacyHeroExposure"
    end
  end

  before do
    require "standard_flags/runtime/active_record_store"
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.track_evaluations = false
    StandardFlags.config.runtime_store = StandardFlags::Runtime::ActiveRecordStore.new
    connection = ActiveRecord::Base.connection
    connection.create_table(:legacy_hero_exposures, force: true) do |t|
      t.string :visitor_id, null: false
      t.string :variant, null: false
      t.datetime :created_at, null: false
    end
    legacy.insert_all(rows.map { |key, value, at| { visitor_id: key, variant: value, created_at: Time.iso8601(at) } })
    first, *rest = fixture["periods"].reverse
    op!(StandardFlags::Operations::ImportExperiment, :imported_hero, salt: fixture["salt"], status: "running",
                                                                     weights: first["weights"], since: first["since"],
                                                                     history: rest.reverse.map { |period| period.transform_keys(&:to_sym) })
    relation = legacy
    StandardFlags.config.exposure_source(:hero_ledger, key: :imported_hero,
                                                       columns: { unit_key: "visitor_id", value: "variant", exposed_at: "created_at" }) do
      relation.all
    end
  end

  after { ActiveRecord::Base.connection.drop_table(:legacy_hero_exposures, if_exists: true) }

  def run(**options)
    StandardFlags::Exposures::Import.call("hero_ledger", **options)
  end

  def stored
    models::Exposure.order(:unit_key).pluck(:unit_key, :value, :exposed_at, :first_exposed_at)
  end

  def counts_row
    models::Rule.find_by!(key: "imported_hero").exposure_counts
  end

  it "imports the fixture ledger in batched statements, verifies it, and re-imports as a no-op" do
    report = nil
    statements = DatabaseHelpers.queries { report = run(apply: true, batch_size: 50) }
    expect([ report.inserted, report.source_digest, report.ledger_digest, report.mismatches, report.verified? ])
      .to eq([ 240, expected["sha256"], expected["sha256"], 2, true ])
    # Per batch: its ids, its rows, one insert; then the rule, a lock, a count and a recount, never per row.
    expect([ statements.grep(/INSERT INTO standard_flags_exposures/).size, statements.size <= (3 * 5) + 8 ]).to eq([ 5, true ])
    expect([ stored.map { |key, value, at, first| [ key, value, at.utc.iso8601(6), first == at ] }, counts_row ])
      .to eq([ rows.sort.map { |key, value, at| [ key, value, at, true ] }, { "1" => expected["counts"] } ])

    again = run(apply: true)
    expect([ again.inserted, again.present, again.ledger_digest, again.verified?, models::Exposure.count ])
      .to eq([ 0, 240, expected["sha256"], true, 240 ])
  end

  it "keeps no unit key in SQL text" do
    statements = DatabaseHelpers.queries { run(apply: true, batch_size: 100) }
    expect(statements.grep(/visitor-0/)).to be_empty
  end

  it "reads a column of a joined table" do
    ActiveRecord::Base.connection.create_table(:legacy_hero_visitors, force: true) { |t| t.string :key, null: false }
    ActiveRecord::Base.connection.execute("INSERT INTO legacy_hero_visitors (key) SELECT visitor_id FROM legacy_hero_exposures ORDER BY id LIMIT 10")
    relation = legacy.joins("JOIN legacy_hero_visitors ON legacy_hero_visitors.key = legacy_hero_exposures.visitor_id")
    StandardFlags.config.exposure_source(:hero_ledger, key: :imported_hero,
                                                       columns: { unit_key: "legacy_hero_visitors.key", value: "variant", exposed_at: "created_at" }) { relation }
    expect(run(since: Time.utc(2026, 1, 1)).to_h.slice(:read, :inserted)).to eq(read: 10, inserted: 10)
  ensure
    ActiveRecord::Base.connection.drop_table(:legacy_hero_visitors, if_exists: true)
  end

  it "rolls a dry run back, writes and recount included, and only its own savepoint inside a host transaction" do
    report = run
    expect([ report.inserted, report.ledger_digest ]).to eq([ 240, expected["sha256"] ])
    expect([ models::Exposure.count, counts_row ]).to eq([ 0, {} ])

    ActiveRecord::Base.transaction do
      legacy.create!(visitor_id: "host-row", variant: "control", created_at: Time.utc(2026, 10, 2))
      expect(run.inserted).to eq(241)
      expect([ models::Exposure.count, legacy.where(visitor_id: "host-row").count ]).to eq([ 0, 1 ])
      raise ActiveRecord::Rollback
    end
  end

  it "rolls everything back when the source fails part-way" do
    failing = Enumerator.new do |out|
      rows.first(120).each { |row| out << row }
      raise IOError, "source went away"
    end
    StandardFlags.config.exposure_source(:hero_ledger, key: :imported_hero) { failing }
    expect { run(apply: true, batch_size: 50) }.to raise_error(IOError)
    expect([ models::Exposure.count, counts_row ]).to eq([ 0, {} ])
  end

  it "filters a relation by the cutoff in SQL in delta mode" do
    cutoff = Time.iso8601(expected["delta_after"])
    report = nil
    statements = DatabaseHelpers.queries { report = run(since: cutoff, apply: true) }
    expect([ report.read, report.inserted, report.verified? ]).to eq([ expected["delta_rows"], expected["delta_rows"], true ])
    expect(statements.grep(/"legacy_hero_exposures"\."created_at" >/)).not_to be_empty
    expect(run(apply: true).to_h.slice(:inserted, :present)).to eq(inserted: 240 - expected["delta_rows"], present: expected["delta_rows"])
  end

  # Asks for `key` on another connection, and returns once that claim is
  # waiting on a lock. pg_locks, not pg_stat_activity: this runs inside the
  # import's transaction, where activity statistics are a snapshot.
  def claim_waiting(key)
    claim = Thread.new do
      models::Record.connection_pool.with_connection { StandardFlags.variant(:imported_hero, for: for_account(key)) }
    end
    waiting = "SELECT count(*) FROM pg_locks WHERE NOT granted"
    Timeout.timeout(5) { sleep 0.01 until ActiveRecord::Base.connection.select_value(waiting).to_i.positive? }
    claim
  end

  # Claims lock the rule row before writing an exposure; the import takes
  # it first too, so a claim for a unit the import has inserted (but not
  # committed) waits for the import and then serves the imported row,
  # rather than the two deadlocking on the row and the rule.
  it "makes live claims wait for the import, then serve the imported variant" do
    key, value, = rows.first
    claim = nil
    source = Enumerator.new do |out|
      rows.each_with_index do |row, index|
        out << row
        claim = claim_waiting(key) if index == 60 # the first batch of 50 is in, uncommitted
      end
    end
    StandardFlags.config.exposure_source(:hero_ledger, key: :imported_hero) { source }
    expect(run(apply: true, batch_size: 50)).to be_verified
    expect([ claim.value, models::Exposure.count ]).to eq([ value, 240 ])
  end

  it "imports 20,000 rows in batched statements, in reasonable time" do
    connection = ActiveRecord::Base.connection
    connection.execute("TRUNCATE legacy_hero_exposures")
    connection.execute(<<~SQL.squish)
      INSERT INTO legacy_hero_exposures (visitor_id, variant, created_at)
      SELECT 'bulk-' || n, (ARRAY['control', 'savings', 'privacy'])[1 + n % 3],
             TIMESTAMP '2026-10-20 10:00:00' + n * INTERVAL '1 second'
      FROM generate_series(1, 20000) AS n
    SQL
    report = nil
    statements = nil
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    statements = DatabaseHelpers.queries { report = run(apply: true, batch_size: 1_000) }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    expect([ report.read, report.inserted, report.verified? ]).to eq([ 20_000, 20_000, true ])
    expect([ statements.grep(/INSERT INTO standard_flags_exposures/).size, statements.size <= 70, elapsed < 60 ]).to eq([ 20, true, true ])
    expect(counts_row["1"].values.sum).to eq(20_000)
    expect(run(batch_size: 5_000).to_h.slice(:inserted, :present)).to eq(inserted: 0, present: 20_000)
  end
end
