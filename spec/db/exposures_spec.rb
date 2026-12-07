require "spec_helper"

RSpec.describe "the exposure ledger on Postgres", :db do
  registry = proc do
    instance_eval(&RuntimeHelpers::REGISTRY)
    flag :logged_checkout, owner: "payments", remove_by: "2027-01-01", final: true, unit: :account, log_exposure: true
  end

  let(:models) { StandardFlags::Runtime::Models }
  let(:store) { StandardFlags::Runtime.store }
  let(:weights) { { "control" => 3_400, "savings" => 3_300, "privacy" => 3_300 } }

  before do
    require "standard_flags/runtime/active_record_store"
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.track_evaluations = false
  end

  def rule!(key, **attributes)
    models::Rule.create!(key: key.to_s, salt: key.to_s, status: "running", **attributes).tap do
      models::State.update_all("revision = revision + 1")
    end
  end

  def unit_of_work(&)
    Rails.application.executor.wrap(&)
  end

  def hashed(key)
    StandardFlags::Bucket.layout(StandardFlags::Bucket.v2("variant", "home_hero", key.to_s), weights, weights.keys)
  end

  def counts(key = :home_hero)
    models::Rule.where(key: key.to_s).pick(:exposure_counts)
  end

  # Loads the rules, so only the reads under test are counted.
  def warm!
    StandardFlags.evaluate(:global_banner)
  end

  describe "query counts", registry: registry do
    before { rule!(:home_hero, variant_weights: weights) }

    it "costs one read, a rule lock and one claim for a fresh unit, asked any number of times in a unit of work" do
      warm!
      fresh = DatabaseHelpers.queries { unit_of_work { 3.times { StandardFlags.variant(:home_hero, for: for_account(1)) } } }
      expect(fresh.size).to eq(3)
      expect(fresh.first).to start_with(%(SELECT "standard_flags_exposures"))
      expect(fresh[1]).to start_with("SELECT 1 FROM standard_flags_rules WHERE id = $1::bigint FOR UPDATE")
      expect(fresh.last).to start_with("WITH input")
    end

    it "costs one read once the unit is exposed" do
      StandardFlags.variant(:home_hero, for: for_account(1))
      existing = DatabaseHelpers.queries do
        unit_of_work do
          StandardFlags.peek(:home_hero, for: for_account(1))
          expect(StandardFlags.evaluate(:home_hero, for: for_account(1)).exposure).to eq(:existing)
        end
      end
      expect(existing.size).to eq(1)
      expect(models::Exposure.count).to eq(1)
      expect(counts).to eq("1" => { hashed(1) => 1 })
    end

    it "answers a batch in three queries" do
      warm!
      accounts = (1..40).map { |id| account(id) }
      batch = DatabaseHelpers.queries { StandardFlags.variants(:home_hero, for: accounts) }
      expect(batch.size).to eq(3)
      expect(models::Exposure.count).to eq(40)
      expect(counts["1"].values.sum).to eq(40)
    end

    it "answers a batch in four queries when the rule has members" do
      models::Rule.where(key: "home_hero").update_all(member_count: 1)
      models::Membership.create!(rule_id: models::Rule.pick(:id), unit: "account", unit_key: "41", value: "savings")
      models::State.update_all("revision = revision + 1")
      warm!
      more = (41..60).map { |id| account(id) }
      answers = nil
      batch = DatabaseHelpers.queries { answers = StandardFlags.variants(:home_hero, for: more) }
      expect(batch.size).to eq(4)
      expect(answers[account(41)]).to eq("savings")
      expect(models::Exposure.count).to eq(19)
    end
  end

  describe "concurrent claims", registry: registry do
    before { rule!(:home_hero, variant_weights: weights) }

    def race(threads)
      barrier = Concurrent::CyclicBarrier.new(threads)
      Array.new(threads) do |index|
        Thread.new do
          models::Record.connection_pool.with_connection do
            barrier.wait
            yield index
          end
        end
      end.map(&:value)
    end

    it "lets exactly one of several writers claim a unit, whatever each would have recorded" do
      id = models::Rule.pick(:id)
      values = %w[control savings privacy control]
      written = race(4) do |index|
        store.claim_exposures(rule_id: id, epoch: 1, unit: :account, entries: [ [ "7", values[index] ] ], replace: false)
      end
      winners = written.reject(&:empty?)
      expect(winners.size).to eq(1)
      expect(models::Exposure.pluck(:unit_key, :value)).to eq([ [ "7", winners.first["7"] ] ])
      expect(counts).to eq("1" => { winners.first["7"] => 1 })
    end

    it "serves every asker the same variant, with one fresh claim" do
      warm!
      served = race(4) { StandardFlags.evaluate(:home_hero, for: for_account(9)) }
      expect(served.map(&:value).uniq).to eq([ hashed(9) ])
      expect(served.map(&:exposure).tally).to eq(fresh: 1, existing: 3)
      expect(models::Exposure.count).to eq(1)
      expect(counts).to eq("1" => { hashed(9) => 1 })
    end

    it "never deadlocks two batches claiming overlapping units in opposite orders" do
      id = models::Rule.pick(:id)
      keys = (1..200).map(&:to_s)
      written = race(2) do |index|
        ordered = index.zero? ? keys : keys.reverse
        store.claim_exposures(rule_id: id, epoch: 1, unit: :account, entries: ordered.map { |key| [ key, "control" ] }, replace: false)
      end
      expect(written.sum(&:size)).to eq(200)
      expect(models::Exposure.count).to eq(200)
      expect(counts).to eq("1" => { "control" => 200 })
    end

    it "never deadlocks two host transactions that each claim a unit, then the other's" do
      id = models::Rule.pick(:id)
      claim = ->(key) { store.claim_exposures(rule_id: id, epoch: 1, unit: :account, entries: [ [ key, "control" ] ], replace: false) }
      race(2) do |index|
        models::Record.transaction do
          claim.call(index.to_s)
          sleep 0.05
          claim.call((1 - index).to_s)
        end
      end
      expect(models::Exposure.pluck(:unit_key)).to contain_exactly("0", "1")
      expect(counts).to eq("1" => { "control" => 2 })
    end

    it "keeps non-sticky counts exact while writers race to change units' values" do
      id = models::Rule.pick(:id)
      keys = (1..20).map(&:to_s)
      race(4) do |index|
        keys.each do |key|
          value = (index + key.to_i).even? ? "control" : "savings"
          store.claim_exposures(rule_id: id, epoch: 1, unit: :account, entries: [ [ key, value ] ], replace: true)
        end
      end
      rows = models::Exposure.group(:value).count
      expect(counts["1"].reject { |_, n| n.zero? }).to eq(rows)
      expect(counts["1"].values.sum).to eq(20)
    end

    it "serves a loser the winner's recorded variant" do
      warm!
      winner = (%w[control savings privacy] - [ hashed(5) ]).first
      allow(StandardFlags::Runtime).to receive(:exposures_of).and_return([])
      models::Exposure.create!(rule_id: models::Rule.pick(:id), epoch: 1, unit: "account", unit_key: "5", value: winner, exposed_at: Time.now)
      expect(StandardFlags.evaluate(:home_hero, for: for_account(5))).to have_attributes(value: winner, exposure: :existing)
      expect(models::Exposure.count).to eq(1)
    end
  end

  describe "memo coherence across contexts of one unit", registry: registry do
    let(:ios) { for_account(1, client: { platform: "ios" }) }
    let(:android) { for_account(1, client: { platform: "android" }) }

    it "serves another writer's winner to a context peeked before the claim" do
      rule!(:home_hero, variant_weights: weights)
      warm!
      winner = (%w[control savings privacy] - [ hashed(1) ]).first
      allow(store).to receive(:claim_exposures).and_wrap_original do |original, **args|
        models::Exposure.create!(rule_id: models::Rule.pick(:id), epoch: 1, unit: "account", unit_key: "1", value: winner, exposed_at: Time.now)
        original.call(**args)
      end
      unit_of_work do
        expect(StandardFlags.peek(:home_hero, for: ios).variant).to eq(hashed(1))
        expect(StandardFlags.evaluate(:home_hero, for: android)).to have_attributes(variant: winner, exposure: :existing)
        expect(StandardFlags.peek(:home_hero, for: ios).variant).to eq(winner)
      end
    end

    it "records a non-sticky value again after another context replaced it" do
      StandardFlags.config.client_platforms = %w[ios android]
      define_flags do
        unit :account, from: ->(ctx) { ctx.account }
        flag :split_checkout, owner: "payments", remove_by: "2027-01-01", final: true, unit: :account, log_exposure: true,
                              expose: [ :web ], platform_default: { ios: true }
      end
      rule!(:split_checkout, percentage_bps: 0)
      unit_of_work do
        served = [ ios, android, ios ].map { |context| StandardFlags.evaluate(:split_checkout, for: context) }
        expect(served.map { |e| [ e.value, e.exposure ] }).to eq([ [ true, :fresh ], [ false, :fresh ], [ true, :fresh ] ])
      end
      expect(models::Exposure.pluck(:value)).to eq(%w[on])
      expect(counts(:split_checkout)).to eq("1" => { "on" => 1, "off" => 0 })
    end
  end

  describe "transactions", registry: registry do
    before { rule!(:home_hero, variant_weights: weights) }

    it "claims inside the host's transaction, rolling back with it" do
      warm!
      models::Record.transaction do
        expect(StandardFlags.evaluate(:home_hero, for: for_account(1)).exposure).to eq(:fresh)
        raise ActiveRecord::Rollback
      end
      expect(models::Exposure.count).to eq(0)
      expect(counts).to eq({})
    end

    it "claims again later in the unit of work when the host rolls the first claim back" do
      warm!
      unit_of_work do
        models::Record.transaction do
          expect(StandardFlags.evaluate(:home_hero, for: for_account(1)).exposure).to eq(:fresh)
          raise ActiveRecord::Rollback
        end
        expect(StandardFlags.evaluate(:home_hero, for: for_account(1)).exposure).to eq(:fresh)
        expect(StandardFlags.evaluate(:home_hero, for: for_account(1)).exposure).to eq(:existing)
      end
      expect(models::Exposure.pluck(:unit_key)).to eq([ "1" ])
      expect(counts).to eq("1" => { hashed(1) => 1 })
    end

    it "claims again when only the host's savepoint around the claim rolls back" do
      warm!
      unit_of_work do
        models::Record.transaction do
          models::Record.transaction(requires_new: true) do
            StandardFlags.variant(:home_hero, for: for_account(1))
            raise ActiveRecord::Rollback
          end
          expect(StandardFlags.evaluate(:home_hero, for: for_account(1)).exposure).to eq(:fresh)
        end
      end
      expect(models::Exposure.count).to eq(1)
    end

    it "never lets a failing cleanup break the host's rollback" do
      warm!
      allow(StandardFlags::Memo).to receive(:clear!).and_raise(IOError)
      expect do
        unit_of_work do
          models::Record.transaction do
            StandardFlags.variant(:home_hero, for: for_account(1))
            raise ActiveRecord::Rollback
          end
        end
      end.to output(/exposure rollback cleanup failed: IOError/).to_stderr
      expect(models::Exposure.count).to eq(0)
    end

    it "claims again for a context that only read the rolled-back claim inside the transaction" do
      warm!
      ios = for_account(1, client: { platform: "ios" })
      unit_of_work do
        models::Record.transaction do
          StandardFlags.variant(:home_hero, for: for_account(1))
          expect(StandardFlags.peek(:home_hero, for: ios).value).to eq(hashed(1))
          raise ActiveRecord::Rollback
        end
        expect(StandardFlags.evaluate(:home_hero, for: ios).exposure).to eq(:fresh)
      end
      expect(models::Exposure.count).to eq(1)
    end

    it "claims again on a single ask (not a batch) and for a unit first read inside the transaction" do
      warm!
      unit_of_work do
        models::Record.transaction do
          expect(StandardFlags.peek(:home_hero, for: for_account(2)).exposure).to be_nil
          expect(StandardFlags.evaluate(:home_hero, for: for_account(2)).exposure).to eq(:fresh)
          expect(StandardFlags.peek(:home_hero, for: for_account(2)).value).to eq(hashed(2))
          raise ActiveRecord::Rollback
        end
        expect(StandardFlags.evaluate(:home_hero, for: for_account(2)).exposure).to eq(:fresh)
      end
      expect(models::Exposure.pluck(:unit_key)).to eq([ "2" ])
    end

    it "keeps the claim memo when the host commits" do
      warm!
      unit_of_work do
        models::Record.transaction { StandardFlags.variant(:home_hero, for: for_account(1)) }
        queries = DatabaseHelpers.queries { StandardFlags.variant(:home_hero, for: for_account(1)) }
        expect(queries).to eq([])
      end
      expect(models::Exposure.count).to eq(1)
    end

    it "rolls back only its savepoint when the claim fails, leaving the host's transaction usable" do
      models::Record.transaction do
        expect do
          store.claim_exposures(rule_id: -1, epoch: 1, unit: :account, entries: [ [ "1", "control" ] ], replace: false)
        end.to raise_error(StandardFlags::Runtime::StoreError, "exposure write failed: ActiveRecord::InvalidForeignKey")
        expect(models::Rule.count).to eq(1)
      end
    end
  end

  describe "counts, reconcile and purge", registry: registry do
    it "moves a non-sticky unit's count when its value changes" do
      rule!(:logged_checkout, percentage_bps: 0)
      warm!
      StandardFlags.evaluate(:logged_checkout, for: for_account(1))
      expect(counts(:logged_checkout)).to eq("1" => { "off" => 1 })
      models::Rule.where(key: "logged_checkout").update_all(percentage_bps: 10_000)
      models::State.update_all("revision = revision + 1")
      StandardFlags::Runtime.expire!
      expect(StandardFlags.evaluate(:logged_checkout, for: for_account(1))).to have_attributes(value: true, exposure: :fresh)
      expect(StandardFlags.evaluate(:logged_checkout, for: for_account(1)).exposure).to eq(:existing)
      expect(counts(:logged_checkout)).to eq("1" => { "off" => 0, "on" => 1 })
      expect(models::Exposure.pluck(:value)).to eq(%w[on])
    end

    it "never deadlocks two purges of the same stopped rule" do
      stopped = rule!(:logged_checkout, status: "stopped", stop_value: "on")
      old = Time.now.utc - (10 * 86_400)
      (1..20).each do |n|
        models::Exposure.create!(rule_id: stopped.id, epoch: 1, unit: "account", unit_key: n.to_s, value: "on", exposed_at: old)
      end
      barrier = Concurrent::CyclicBarrier.new(2)
      allow(models::Exposure).to receive(:where).and_wrap_original do |original, *args, **kwargs|
        barrier.wait(1) # both purges hold their rule lock before deleting, if the lock lets them
        original.call(*args, **kwargs)
      end
      results = Array.new(2) do
        Thread.new { models::Record.connection_pool.with_connection { store.purge_exposures(logged_checkout: Time.now.utc) } }
      end.map(&:value)
      expect(results.map { |r| r[:logged_checkout] }.sort).to eq([ 0, 20 ])
      expect(counts(:logged_checkout)).to eq({})
    end

    it "reconciles counts that drifted, per epoch, and reads them back" do
      rule = rule!(:home_hero, variant_weights: weights)
      rule!(:strict_gates)
      [ [ "1", "savings", 1 ], [ "2", "savings", 1 ], [ "1", "control", 2 ] ].each do |key, value, epoch|
        models::Exposure.create!(rule_id: rule.id, epoch: epoch, unit: "account", unit_key: key, value: value, exposed_at: Time.now)
      end
      models::Rule.where(id: rule.id).update_all(exposure_counts: { "1" => { "savings" => 5 } })
      expect(StandardFlags::Runtime.reconcile_exposures!).to eq(
        [ [ :home_hero, { "1" => { "savings" => 5 } }, { "1" => { "savings" => 2 }, "2" => { "control" => 1 } } ] ]
      )
      expect(StandardFlags::Runtime.reconcile_exposures!([ :home_hero ])).to eq([])
      expect(store.exposure_counts(%w[home_hero strict_gates]))
        .to eq(home_hero: { "1" => { "savings" => 2 }, "2" => { "control" => 1 } }, strict_gates: {})
    end

    it "purges a stopped rule's old exposures, never a running or paused rule's, and recounts" do
      running = rule!(:home_hero, variant_weights: weights)
      paused = rule!(:strict_gates, status: "paused")
      stopped = rule!(:logged_checkout, status: "stopped", stop_value: "on")
      old = Time.now.utc - (10 * 86_400)
      [ [ running, "1", old ], [ paused, "1", old ], [ stopped, "1", old ], [ stopped, "2", Time.now.utc ] ].each do |owner, key, at|
        models::Exposure.create!(rule_id: owner.id, epoch: 1, unit: "account", unit_key: key, value: "on", exposed_at: at)
      end
      StandardFlags.config.exposure_retention = 86_400
      expect(StandardFlags::Runtime.purge_exposures!).to eq(logged_checkout: 1)
      expect(models::Exposure.where(rule_id: [ running.id, paused.id ]).count).to eq(2)
      expect(counts(:logged_checkout)).to eq("1" => { "on" => 1 })
      expect(store.purge_exposures(home_hero: Time.now.utc, strict_gates: Time.now.utc)).to eq({})
    end
  end

  describe "privacy", registry: registry do
    it "binds unit keys under the filtered name and never puts them in SQL text" do
      rule!(:home_hero, variant_weights: weights)
      warm!
      payloads = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| payloads << payload }
      StandardFlags.variant(:home_hero, for: for_account("8675309"))
      ActiveSupport::Notifications.unsubscribe(subscriber)
      exposure_sql = payloads.select { |p| p[:name] != "SCHEMA" && p[:sql].include?("standard_flags_exposures") }
      expect(exposure_sql.size).to eq(2)
      expect(exposure_sql.map { |p| p[:sql] }).to all(satisfy { |sql| !sql.include?("8675309") })
      key_binds = exposure_sql.flat_map { |p| p[:binds] }.select { |b| b.respond_to?(:value) && b.value == "8675309" }
      expect(key_binds.map(&:name).uniq).to eq([ "unit_key" ])
      expect(models::Exposure.first.inspect).to include("unit_key: [FILTERED]")
    end
  end

  describe "an app that hasn't run the exposures migration", registry: registry do
    after do
      models::Rule.reset_column_information
      models::Exposure.reset_column_information
    end

    # Inside the example's transaction, so the rollback restores them.
    def drop_exposure_schema!
      connection = models::Record.connection
      connection.drop_table(:standard_flags_exposures)
      connection.remove_column(:standard_flags_rules, :exposure_epoch)
      connection.remove_column(:standard_flags_rules, :exposure_counts)
      models::Rule.reset_column_information
    end

    it "answers that there is no ledger when the check can't reach the database" do
      broken = StandardFlags::Runtime::ActiveRecordStore.new
      allow(models::Record).to receive(:with_connection).and_raise(ActiveRecord::ConnectionNotEstablished)
      expect(broken.exposures?).to be(false)
    end

    it "looks again for the ledger a minute after finding none" do
      fresh = StandardFlags::Runtime::ActiveRecordStore.new
      clock = [ 100.0 ]
      allow(fresh).to receive(:monotonic) { clock.first }
      models::Record.transaction do
        drop_exposure_schema!
        expect(fresh.exposures?).to be(false)
        raise ActiveRecord::Rollback
      end
      expect(fresh.exposures?).to be(false)
      clock[0] += StandardFlags::Runtime::ActiveRecordStore::RECHECK
      allow(models::Rule).to receive(:reset_column_information).and_call_original
      expect(fresh.exposures?).to be(true)
      expect(models::Rule).to have_received(:reset_column_information).once
    end

    it "keeps serving experiments by hash, records nothing, and warns" do
      models::Record.transaction do
        rule!(:home_hero, variant_weights: weights)
        drop_exposure_schema!
        old = StandardFlags::Runtime::ActiveRecordStore.new
        StandardFlags.config.runtime_store = old
        expect(old.exposures?).to be(false)
        expect(StandardFlags::Runtime.status[:warnings]).to include(a_string_including("standard_flags_exposures is missing"))
        expect(StandardFlags.evaluate(:home_hero, for: for_account(1))).to have_attributes(value: hashed(1), exposure: nil)
        expect(old.load.rules.first.exposure_epoch).to eq(1)
        result = StandardFlags::Operations::Ramp.call(:home_hero, bps: 5_000, actor: StandardFlags::Actor.system("spec"), reason: "spec")
        expect(result).to be_success
        raise ActiveRecord::Rollback
      end
    end
  end
end
