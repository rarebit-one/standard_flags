require "spec_helper"
require "json"

# Exposures::Import against the in-memory store, with a fixture ledger made
# by an independent implementation: version 1 buckets under a two-period
# weight history, two hand-edited rows, the expected counts and digest.
RSpec.describe StandardFlags::Exposures::Import, registry: OperationHelpers::REGISTRY do
  let(:fixture) { JSON.parse(File.read(File.expand_path("../fixtures/exposure_import/ledger.json", __dir__))) }
  let(:store) { StandardFlags::Runtime::MemoryStore.new }
  let(:rows) { fixture["rows"] }
  let(:expected) { fixture["expected"] }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    import_rule
  end

  def import_rule(status: "running")
    first, *rest = fixture["periods"].reverse
    op!(StandardFlags::Operations::ImportExperiment, :imported_hero, salt: fixture["salt"], status: status,
                                                                     weights: first["weights"], since: first["since"],
                                                                     history: rest.reverse.map { |period| period.transform_keys(&:to_sym) })
  end

  def source(list = rows, key: :imported_hero, &block)
    block ||= ->(_since) { list }
    StandardFlags.config.exposure_source(:hero_ledger, key: key, &block)
  end

  def run(**options)
    described_class.call("hero_ledger", **options)
  end

  def ledger
    store.exposure_rows(:imported_hero).to_h { |row| [ row.unit_key, [ row.value, row.exposed_at.iso8601(6) ] ] }
  end

  describe "the fixture ledger" do
    before { source }

    it "imports, and its report matches the independently computed counts, digest and mismatches" do
      report = run(apply: true, batch_size: 50)
      expect(report.to_h.slice(:read, :inserted, :present, :conflicting, :duplicates, :rejected))
        .to eq(read: 240, inserted: 240, present: 0, conflicting: 0, duplicates: 0, rejected: 0)
      expect([ report.source_counts, report.ledger_counts, report.source_digest, report.ledger_digest, report.verified? ])
        .to eq([ expected["counts"], expected["counts"], expected["sha256"], expected["sha256"], true ])
      expect([ report.checked, report.mismatches, report.before_history, report.unchecked ]).to eq([ 240, 2, 0, nil ])
      expect(report.listed.map { |entry| entry.exposed_at.iso8601(6) }).to eq(expected["mismatched_at"])
      expect([ ledger, store.reads[:import_exposures] ]).to eq([ rows.to_h { |key, value, at| [ key, [ value, at ] ] }, 5 ]) # batches of 50
    end

    it "keeps each imported unit's variant, hand-edited ones included, and its first exposure time" do
      run(apply: true)
      rows.first(60).each { |key, value, _| expect(StandardFlags.variant(:imported_hero, for: for_account(key))).to eq(value) }
      key, _, at = rows.first
      first_seen = store.instance_variable_get(:@first_exposed).find { |(_, _, unit_key), _| unit_key == key }.last
      expect(first_seen.iso8601(6)).to eq(at)
      expect(StandardFlags::Exposures.counts(:imported_hero)).to eq(expected["counts"])
      expect(store.exposure_counts([ :imported_hero ])).to eq(imported_hero: { "1" => expected["counts"] })
    end

    it "re-imports as a no-op with the same report" do
      first = run(apply: true)
      before = ledger
      again = run(apply: true)
      expect(again.to_h.slice(:read, :inserted, :present, :conflicting)).to eq(read: 240, inserted: 0, present: 240, conflicting: 0)
      expect([ again.source_digest, again.ledger_digest, again.ledger_counts, again.mismatches ])
        .to eq([ first.source_digest, first.ledger_digest, first.ledger_counts, first.mismatches ])
      expect(again).to be_verified
      expect(ledger).to eq(before)
    end

    it "rolls a dry run back, after reporting what it would write" do
      report = run
      expect([ report.dry_run, report.inserted, report.ledger_digest, report.verified? ]).to eq([ true, 240, expected["sha256"], true ])
      expect(store.exposure_rows(:imported_hero)).to be_empty
      expect(store.exposure_counts([ :imported_hero ])).to eq(imported_hero: {})
    end

    it "tests each imported period's exposures against its own weights" do
      run(apply: true)
      periods = StandardFlags::Exposures.srm(:imported_hero)[:periods]
      expect(periods.map { |period| period[:weights]["privacy"] }).to eq([ 0, 3_300 ])
      expect(periods.first[:result].status).to eq(:ok)
      expect(periods.map { |period| period[:result].status }).not_to include(:mismatch, :unknown_weights)
    end

    it "copies only rows newer than a cutoff in delta mode, then verifies them" do
      cutoff = Time.iso8601(expected["delta_after"])
      source(rows.reject { |_, _, at| Time.iso8601(at) > cutoff })
      run(apply: true)
      source
      delta = run(since: cutoff, apply: true)
      expect(delta.to_h.slice(:read, :inserted, :present)).to eq(read: expected["delta_rows"], inserted: expected["delta_rows"], present: 0)
      expect([ delta.since, delta.ledger_rows, delta.ledger_only, delta.verified? ]).to eq([ cutoff, expected["delta_rows"], 0, true ])
      expect(run.to_h.slice(:inserted, :present, :source_digest, :ledger_digest))
        .to eq(inserted: 0, present: 240, source_digest: expected["sha256"], ledger_digest: expected["sha256"])
    end

    it "hands the cutoff to the source, so it can filter at the source" do
      seen = []
      source { |since| seen << since && rows }
      run(since: "2026-10-25T09:00:00Z")
      run
      expect(seen).to eq([ Time.utc(2026, 10, 25, 9), nil ])
    end

    it "renders a report with no unit key in it" do
      text = run(apply: true).render
      expect(text).to include("import of hero_ledger into :imported_hero epoch 1 (applied)", "rows: 240 read, 240 inserted",
                              "control: #{expected['counts']['control']} / #{expected['counts']['control']}",
                              "sha256 source: #{expected['sha256']}", "verified: the ledger holds exactly",
                              "240 rows checked", "2 hold another value", "mismatch: #{expected['mismatched_at'].first} holds")
      expect(text).not_to include("visitor-")
      expect(run.render).to include("(dry run, rolled back)", "240 already present")
    end
  end

  describe "rows that don't verify" do
    it "rejects blank keys, undeclared values and missing times, listing them without keys, and doesn't verify" do
      source([ [ "", "control", "2026-10-02T00:00:00Z" ], [ "a", "retired", "2026-10-02T00:00:00Z" ], [ "b", "control", "soon" ],
               [ "c", "control", nil ], *rows.first(3) ])
      report = run(apply: true)
      expect([ report.read, report.rejected, report.inserted, report.verified? ]).to eq([ 7, 4, 3, false ])
      expect(report.listed.map(&:reason).sort).to eq(%i[blank_unit_key no_exposed_at no_exposed_at undeclared_value])
      text = report.render
      expect(text).to include("NOT verified: 4 rows rejected", "rejected (undeclared value): 2026-10-02T00:00:00.000000Z value \"retired\"")
      expect(text).not_to match(/"a"|"b"|"c"/)
    end

    it "reports a unit the ledger holds with another row as conflicting, and duplicates in the source" do
      key, value, at = rows.first
      other = (fixture["variants"] - [ value ]).first
      store.put_exposure(:imported_hero, unit: :account, unit_key: key, value: other, exposed_at: Time.iso8601(at))
      source([ rows[0], rows[1], rows[1] ])
      report = run(apply: true, batch_size: 2)
      expect(report.to_h.slice(:read, :inserted, :conflicting, :duplicates)).to eq(read: 3, inserted: 1, conflicting: 1, duplicates: 1)
      expect([ report.ledger_counts.values.sum, report.verified? ]).to eq([ 2, false ])
      expect(report.render).to include("the digests differ", "1 units hold a different row", "1 units appear more than once")
      expect(ledger[key]).to eq([ other, at ]) # never overwritten
    end

    it "counts ledger rows no source row matched" do
      store.put_exposure(:imported_hero, unit: :account, unit_key: "claimed-in-the-gem", value: "control")
      source(rows.first(10))
      report = run
      expect([ report.ledger_rows, report.ledger_only, report.verified? ]).to eq([ 11, 1, true ])
    end

    it "lists rows exposed before the first period" do
      source([ [ "early", "control", "2026-09-01T00:00:00Z" ] ])
      report = run
      expect([ report.before_history, report.listed.map(&:reason) ]).to eq([ 1, [ :before_history ] ])
      expect(report.render).to include("before the first period: 2026-09-01T00:00:00.000000Z holds control")
    end
  end

  describe "the assignment check" do
    it "recomputes a version 2 rule's variants too" do
      op!(StandardFlags::Operations::SetVariants, :home_hero, weights: { "control" => 5_000, "savings" => 5_000 })
      op!(StandardFlags::Operations::Start, :home_hero)
      salt = store.rule(:home_hero).salt
      at = (Time.now.utc + 60).iso8601(6)
      list = (1..30).map do |id|
        [ "v2-#{id}", StandardFlags::Bucket.layout(StandardFlags::Bucket.v2("variant", salt, "v2-#{id}"),
                                                    { "control" => 5_000, "savings" => 5_000 }, %w[control savings privacy]), at ]
      end
      source(list, key: :home_hero)
      report = run
      expect([ report.checked, report.mismatches, report.before_history, report.unchecked ]).to eq([ 30, 0, 0, nil ])
    end

    it "says why it can't check a rule with a percentage, no weights, or a period with no start" do
      source([ [ "u1", "control", "2026-10-02T00:00:00Z" ] ], key: :home_hero)
      store.put_rule(:home_hero, status: :running, percentage_bps: 5_000, rollout_value: "savings")
      expect(run.unchecked).to eq("the rule has a percentage")
      store.put_rule(:home_hero, percentage_bps: nil, rollout_value: nil)
      expect(run.unchecked).to eq("the rule has no variant weights")
      store.put_rule(:home_hero, variant_weights: { "control" => 10_000 }, weight_history: [ { "epoch" => 1, "since" => nil, "weights" => { "control" => 10_000 } } ])
      expect(run.unchecked).to eq("the rule's weight history has a period with no start")
    end

    it "lists at most #{described_class::LISTED} rows of each kind, and counts them all" do
      source((1..25).map { |i| [ "early-#{i}", "control", "2026-09-01T00:00:#{format('%02d', i)}Z" ] })
      report = run
      expect([ report.before_history, report.listed.size ]).to eq([ 25, described_class::LISTED ])
    end
  end

  describe "sources" do
    it "takes a Source as well as a name" do
      given = described_class::Source.build(name: :inline, key: :imported_hero, columns: {}, rows: -> { rows.first(5) })
      expect(described_class.call(given)).to have_attributes(source: "inline", inserted: 5)
    end

    it "takes Hashes (symbol or string keys), objects answering the fields, and anything with each" do
      row = Struct.new(:unit_key, :value, :exposed_at)
      items = [ { unit_key: "h1", value: :control, exposed_at: Time.utc(2026, 10, 2) },
                { "unit_key" => "h2", "value" => "savings", "exposed_at" => "2026-10-02T00:00:00Z" },
                row.new("o1", "control", Time.utc(2026, 10, 3)) ]
      eachable = Class.new { define_method(:each) { |&block| items.each(&block) } }.new
      StandardFlags.config.exposure_source(:hero_ledger, key: :imported_hero) { eachable }
      report = run(apply: true)
      expect([ report.inserted, report.verified? ]).to eq([ 3, true ])
      expect(ledger.keys).to contain_exactly("h1", "h2", "o1")
    end

    it "rolls back everything when the source raises part-way" do
      broken = Enumerator.new do |out|
        rows.first(5).each { |r| out << r }
        raise IOError, "source went away"
      end
      source { broken }
      expect { run(apply: true, batch_size: 2) }.to raise_error(IOError, "source went away")
      expect(store.exposure_rows(:imported_hero)).to be_empty
    end

    it "doesn't check assignment for a flag that records units outside its split" do
      define_flags do
        instance_eval(&OperationHelpers::REGISTRY)
        mode :logged_gates, owner: "platform", preset: :sensor, unit: :account, log_exposure: true
      end
      store.put_rule(:logged_gates, status: :running, percentage_bps: 1_000, rollout_value: "on")
      source([ [ "m1", "off", "2026-10-02T00:00:00Z" ] ], key: :logged_gates)
      report = run(apply: true)
      expect([ report.inserted, report.checked, report.unchecked ]).to eq([ 1, 0, "a mode also records units outside its split" ])
      expect(report.render).to include("assignment: not checked (a mode also records units outside its split)")
    end

    it "refuses a missing source and bad options" do
      expect { run }.to raise_error(ArgumentError, /no exposure source "hero_ledger"/)
      source
      expect { run(batch_size: 0) }.to raise_error(ArgumentError, /batch_size/)
      expect { run(since: "last week") }.to raise_error(ArgumentError, /not a time/)
    end

    it "refuses a flag it can't import into" do
      source(key: :nope)
      expect { run }.to raise_error(ArgumentError, /unknown flag :nope/)
      source(key: :new_checkout)
      expect { run }.to raise_error(ArgumentError, /records no exposures/)
      source(key: :home_hero)
      expect { run }.to raise_error(ArgumentError, /no stored rule for :home_hero/)
      allow(StandardFlags::Runtime).to receive(:exposures?).and_return(false)
      source
      expect { run }.to raise_error(ArgumentError, /keeps no exposure ledger/)
    end

    it "checks a source's declaration" do
      expect { StandardFlags.config.exposure_source(:x, key: :imported_hero) }.to raise_error(ArgumentError, /block/)
      expect { StandardFlags.config.exposure_source(:x, key: :a, columns: { nope: "x" }) { [] } }.to raise_error(ArgumentError, /columns: takes/)
      expect { StandardFlags.config.exposure_source(:x, key: :a, columns: { value: "x; drop" }) { [] } }
        .to raise_error(ArgumentError, /plain identifier/)
    end
  end

  describe "config.count_filter" do
    it "shows suppressed cells as suppressed and hides the totals" do
      source(rows.first(4))
      StandardFlags.config.count_filter = ->(counts, **) { counts.transform_values { |n| n < 3 ? nil : n } }
      text = run.render
      expect(text).to include("totals hidden", "assignment: checked; counts hidden", ": suppressed / suppressed")
      expect(text).not_to include("rows:")
    end
  end

  describe "the rake task" do
    before { source }

    def task(env)
      allow(ENV).to receive(:[]).and_call_original
      env.each { |name, value| allow(ENV).to receive(:[]).with(name).and_return(value) }
      RakeTasks.invoke("flags:import_exposures")
    end

    it "dry-runs by default, applies with APPLY=1, and takes SINCE= and BATCH=" do
      expect { task("SOURCE" => "hero_ledger", "DRY_RUN" => "1") }.to output(/dry run, rolled back.*verified:/m).to_stdout
      expect(store.exposure_rows(:imported_hero)).to be_empty
      expect { task("SOURCE" => "hero_ledger", "APPLY" => "1", "BATCH" => "100") }.to output(/\(applied\)/).to_stdout
      expect(store.exposure_rows(:imported_hero).size).to eq(240)
      expect { task("SOURCE" => "hero_ledger", "SINCE" => expected["delta_after"]) }.to output(/rows after .*0 inserted/m).to_stdout
    end

    it "exits 1 when the copy doesn't verify" do
      source([ [ "", "control", "2026-10-02T00:00:00Z" ] ])
      expect { expect { task("SOURCE" => "hero_ledger") }.to output(/NOT verified/).to_stdout }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
    end

    it "aborts on bad input" do
      expect { task("SOURCE" => "") }.to raise_error(SystemExit).and output(/SOURCE= is required/).to_stderr
      expect { task("SOURCE" => "hero_ledger", "DRY_RUN" => "1", "APPLY" => "1") }.to raise_error(SystemExit).and output(/not both/).to_stderr
      expect { task("SOURCE" => "nope") }.to raise_error(SystemExit).and output(/no exposure source/).to_stderr
      expect { task("SOURCE" => "hero_ledger", "BATCH" => "x") }.to raise_error(SystemExit).and output(/invalid value/).to_stderr
    end
  end
end
