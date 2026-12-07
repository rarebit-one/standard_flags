require "spec_helper"
require "pp"

RSpec.describe StandardFlags::Exposures do
  registry = proc do
    instance_eval(&RuntimeHelpers::REGISTRY)
    experiment :checkout_copy, owner: "growth", variants: %w[control short long], unit: :account, sticky: false
    flag :logged_checkout, owner: "payments", remove_by: "2027-01-01", final: true, unit: :account, log_exposure: true
    mode :logged_gates, owner: "platform", preset: :sensor, unit: :account, log_exposure: true
    experiment :banner_copy, owner: "growth", variants: %w[control bold], expose: { web: :bannerCopy }, unit: :account
  end

  let(:weights) { { "control" => 3_400, "savings" => 3_300, "privacy" => 3_300 } }
  let(:store) { StandardFlags::Testing.runtime_store }

  def unit_of_work(&)
    Rails.application.executor.wrap(&)
  end

  def rows(key = :home_hero)
    store.exposure_rows(key).map { |e| [ e.unit_key, e.value, e.epoch ] }
  end

  def hashed(key, salt: "home_hero", weights: self.weights)
    StandardFlags::Bucket.layout(StandardFlags::Bucket.v2("variant", salt, key), weights, weights.keys)
  end

  # An account id whose home_hero hash is `value`.
  def account_hashed_to(value)
    (1..200).find { |id| hashed(id.to_s) == value }
  end

  describe "declarations", registry: registry do
    it "makes experiments sticky by default and lets one opt out" do
      expect(StandardFlags.registry[:home_hero]).to have_attributes(sticky?: true, logs_exposures?: true)
      expect(StandardFlags.registry[:checkout_copy]).to have_attributes(sticky?: false, logs_exposures?: true)
      expect(StandardFlags.registry[:logged_checkout]).to have_attributes(sticky?: false, logs_exposures?: true)
      expect(StandardFlags.registry[:new_checkout]).to have_attributes(sticky?: false, logs_exposures?: false)
    end

    it "refuses bad values and log_exposure without a unit" do
      expect { define_flags { experiment :x, owner: "o", variants: %w[a b], sticky: "yes" } }
        .to raise_error(StandardFlags::DefinitionError, /sticky: must be true or false/)
      expect { define_flags { flag :x, owner: "o", remove_by: "2027-01-01", final: true, log_exposure: 1 } }
        .to raise_error(StandardFlags::DefinitionError, /log_exposure: must be true or false/)
      expect { define_flags { flag :x, owner: "o", remove_by: "2027-01-01", final: true, log_exposure: true } }
        .to raise_error(StandardFlags::DefinitionError, /log_exposure: needs a unit/)
    end

    it "refuses either attribute on the wrong kind" do
      expect { define_flags { kill_switch :x, owner: "o", log_exposure: true } }
        .to raise_error(StandardFlags::DefinitionError, /unknown attribute\(s\): :log_exposure/)
      expect { define_flags { flag :x, owner: "o", remove_by: "2027-01-01", final: true, sticky: true } }
        .to raise_error(StandardFlags::DefinitionError, /unknown attribute\(s\): :sticky/)
      expect { define_flags { experiment :x, owner: "o", variants: %w[a b], log_exposure: true } }
        .to raise_error(StandardFlags::DefinitionError, /unknown attribute\(s\): :log_exposure/)
    end
  end

  describe "asking for an experiment's variant", registry: registry do
    before { with_rule(:home_hero, variants: weights) }

    it "claims a fresh exposure once per unit of work; a second ask finds it" do
      id = account_hashed_to("savings")
      first = unit_of_work { [ StandardFlags.evaluate(:home_hero, for: for_account(id)), StandardFlags.evaluate(:home_hero, for: for_account(id)) ] }
      expect(first.map(&:exposure)).to eq(%i[fresh existing])
      expect(first.first).to have_attributes(value: "savings", reason: "SPLIT", rule_id: "variants")
      expect(first.first).to be_fresh
      expect(store.reads[:claim_exposures]).to eq(1)
    end

    it "finds the exposure in later units of work, and counts it once" do
      id = account_hashed_to("savings")
      unit_of_work { StandardFlags.variant(:home_hero, for: for_account(id)) }
      again = unit_of_work { StandardFlags.evaluate(:home_hero, for: for_account(id)) }
      expect(again).to have_attributes(value: "savings", exposure: :existing)
      expect(again).not_to be_fresh
      expect(rows).to eq([ [ id.to_s, "savings", 1 ] ])
      expect(store.exposure_counts([ :home_hero ])).to eq(home_hero: { "1" => { "savings" => 1 } })
      expect(store.reads[:claim_exposures]).to eq(1)
    end

    it "keeps an exposed unit's variant when the weights change or the percentage drops" do
      id = account_hashed_to("savings")
      unit_of_work { StandardFlags.variant(:home_hero, for: for_account(id)) }

      with_rule(:home_hero, variants: { "control" => 0, "savings" => 0, "privacy" => 10_000 })
      expect(unit_of_work { StandardFlags.variant(:home_hero, for: for_account(id)) }).to eq("savings")
      with_rule(:home_hero, variants: weights, percentage: 0)
      expect(unit_of_work { StandardFlags.evaluate(:home_hero, for: for_account(id)) })
        .to have_attributes(value: "savings", reason: "SPLIT", rule_id: "variants", exposure: :existing)
      expect(rows).to eq([ [ id.to_s, "savings", 1 ] ])
    end

    it "reads exposures of the rule's current epoch only" do
      id = account_hashed_to("savings")
      store.put_exposure(:home_hero, unit: :account, unit_key: id.to_s, value: "privacy", epoch: 1)
      store.put_rule(:home_hero, exposure_epoch: 2)
      expect(StandardFlags.evaluate(:home_hero, for: for_account(id))).to have_attributes(value: "savings", exposure: :fresh)
      expect(rows).to contain_exactly([ id.to_s, "privacy", 1 ], [ id.to_s, "savings", 2 ])
    end

    it "costs one exposure read per unit per unit of work, shared by every experiment of the unit" do
      with_rule(:checkout_copy, variants: { "control" => 5_000, "short" => 5_000, "long" => 0 })
      unit_of_work do
        3.times { StandardFlags.peek(:home_hero, for: for_account(1)) }
        StandardFlags.variant(:home_hero, for: for_account(1))
        StandardFlags.variant(:checkout_copy, for: for_account(1))
      end
      expect(store.reads[:exposures]).to eq(1)
    end

    it "serves an exposure value the flag can't take as a PARSE_ERROR" do
      store.put_exposure(:home_hero, unit: :account, unit_key: "1", value: "retired")
      expect(StandardFlags.evaluate(:home_hero, for: for_account(1))).to have_attributes(value: "control", error_code: "PARSE_ERROR")
    end
  end

  describe "paths that never write", registry: registry do
    before { with_rule(:home_hero, variants: weights) }

    let(:id) { account_hashed_to("privacy") }

    it "peek answers the same as asking, from the ledger, and claims nothing" do
      expect(StandardFlags.peek(:home_hero, for: for_account(id))).to have_attributes(value: "privacy", exposure: nil)
      store.put_exposure(:home_hero, unit: :account, unit_key: id.to_s, value: "control")
      expect(StandardFlags.peek(:home_hero, for: for_account(id))).to have_attributes(value: "control", exposure: nil)
      expect(store.reads[:claim_exposures]).to eq(0)
    end

    it "payload, OFREP, snapshot and reader peeks claim nothing" do
      with_rule(:banner_copy, variants: { "control" => 0, "bold" => 10_000 })
      context = for_account(id)
      expect(StandardFlags.payload(:web, for: context)).to include("bannerCopy" => "bold")
      expect(StandardFlags.payload(:web, for: context, format: :ofrep)["flags"].first).to include("variant" => "bold")
      expect(StandardFlags.snapshot(for: context).variant(:home_hero)).to eq("privacy")
      expect(StandardFlags.reader(for: context).peek(:home_hero).value).to eq("privacy")
      expect(store.exposure_rows).to be_empty
    end

    it "an ENV pin, a test override, a membership or a missing unit key claims nothing" do
      StandardFlags.config.env_source = { "STANDARD_FLAGS_HOME_HERO" => "savings" }
      expect(StandardFlags.evaluate(:home_hero, for: for_account(id))).to have_attributes(reason: "ENV_PIN", exposure: nil)
      StandardFlags.config.env_source = {}
      with_variant(:home_hero, "savings") { expect(StandardFlags.evaluate(:home_hero, for: for_account(id)).exposure).to be_nil }
      with_members(:home_hero, account(id), value: "savings")
      expect(StandardFlags.evaluate(:home_hero, for: for_account(id))).to have_attributes(rule_id: "allow", exposure: nil)
      expect(StandardFlags.evaluate(:home_hero)).to have_attributes(error_code: "TARGETING_KEY_MISSING", exposure: nil)
      expect(store.exposure_rows).to be_empty
    end

    it "a stopped, paused or draft rule claims nothing" do
      %i[stopped paused draft].each do |status|
        with_rule(:home_hero, status: status, variants: weights, stop: "savings")
        expect(StandardFlags.evaluate(:home_hero, for: for_account(id)).exposure).to be_nil
      end
      expect(store.exposure_rows).to be_empty
    end

    it "a static rule claims nothing" do
      define_flags do
        unit :account, from: ->(ctx) { ctx.account }
        experiment :home_hero, owner: "growth", variants: %w[control savings privacy], unit: :account
        static_rule :home_hero, variant_weights: { "control" => 0, "savings" => 10_000, "privacy" => 0 }
      end
      StandardFlags::Testing.reset!
      StandardFlags.config.runtime_rules = true
      StandardFlags.config.runtime_store = StandardFlags::Runtime::MemoryStore.new
      expect(StandardFlags.evaluate(:home_hero, for: for_account(1))).to have_attributes(value: "savings", exposure: nil)
      expect(StandardFlags.config.runtime_store.exposure_rows).to be_empty
    end

    it "a store without the ledger serves the hash and records nothing" do
      rule = StandardFlags::Runtime::Rule.build(id: 1, key: :home_hero, status: "running", salt: "home_hero", variant_weights: weights)
      StandardFlags::Testing.reset!
      StandardFlags.config.runtime_rules = true
      StandardFlags.config.runtime_store = RuntimeHelpers::RawStore.new(rule)
      expect(StandardFlags.evaluate(:home_hero, for: for_account(id))).to have_attributes(value: "privacy", exposure: nil)
    end
  end

  describe "a missing unit key", registry: registry do
    it "gets the variant a split gives all the weight, without an exposure" do
      with_rule(:home_hero, variants: { "control" => 0, "savings" => 10_000, "privacy" => 0 })
      expect(StandardFlags.evaluate(:home_hero)).to have_attributes(value: "savings", reason: "SPLIT", rule_id: "variants", exposure: nil)
      with_rule(:home_hero, variants: { "control" => 0, "savings" => 10_000, "privacy" => 0 }, percentage: 10_000)
      expect(StandardFlags.evaluate(:home_hero).value).to eq("savings")
      expect(store.exposure_rows).to be_empty
    end

    it "still misses with a percentage short of 10,000, a mixed split, or unmet client conditions" do
      with_rule(:home_hero, variants: { "control" => 0, "savings" => 10_000, "privacy" => 0 }, percentage: 9_999)
      expect(StandardFlags.evaluate(:home_hero).error_code).to eq("TARGETING_KEY_MISSING")
      with_rule(:home_hero, variants: weights)
      expect(StandardFlags.evaluate(:home_hero).error_code).to eq("TARGETING_KEY_MISSING")
      with_rule(:home_hero, variants: { "control" => 0, "savings" => 10_000, "privacy" => 0 }, platforms: %w[ios])
      expect(StandardFlags.evaluate(:home_hero).error_code).to eq("TARGETING_KEY_MISSING")
    end

    it "still misses on a rule with segments, which would decide first for a unit with a key" do
      StandardFlags.config.segment_resolver = ->(name, _context) { name == "staff" }
      with_rule(:home_hero, variants: { "control" => 0, "savings" => 10_000, "privacy" => 0 }, segments: { staff: "control" })
      expect(StandardFlags.evaluate(:home_hero).error_code).to eq("TARGETING_KEY_MISSING")
      expect(StandardFlags.evaluate(:home_hero, for: for_account(1))).to have_attributes(value: "control", rule_id: "segment:staff")
    end

    it "still misses on a hash version 1 rule with a percentage and weights" do
      with_rule(:home_hero, variants: { "control" => 0, "savings" => 10_000, "privacy" => 0 }, percentage: 10_000, hash_version: 1)
      expect(StandardFlags.evaluate(:home_hero).error_code).to eq("TARGETING_KEY_MISSING")
    end
  end

  describe "flags that log exposures", registry: registry do
    let(:inside) { account_id("logged_checkout", 5_000, inside: true) }
    let(:outside) { account_id("logged_checkout", 5_000, inside: false) }

    it "records units inside and outside the percentage, once each" do
      with_rule(:logged_checkout, percentage: 5_000)
      expect(StandardFlags.evaluate(:logged_checkout, for: for_account(inside))).to have_attributes(value: true, exposure: :fresh)
      expect(StandardFlags.evaluate(:logged_checkout, for: for_account(outside))).to have_attributes(value: false, reason: "DEFAULT", exposure: :fresh)
      expect(StandardFlags.on?(:logged_checkout, for: for_account(inside))).to be(true)
      expect(StandardFlags.evaluate(:logged_checkout, for: for_account(inside)).exposure).to eq(:existing)
      expect(store.reads[:claim_exposures]).to eq(2)
    end

    it "rewrites a unit's row, and moves its count, when its value changes" do
      with_rule(:logged_checkout, percentage: 5_000)
      [ inside, outside ].each { |id| StandardFlags.on?(:logged_checkout, for: for_account(id)) }
      with_rule(:logged_checkout, percentage: 10_000)
      expect(StandardFlags.evaluate(:logged_checkout, for: for_account(outside))).to have_attributes(value: true, exposure: :fresh)
      expect(rows(:logged_checkout)).to contain_exactly([ inside.to_s, "on", 1 ], [ outside.to_s, "on", 1 ])
      expect(store.exposure_counts([ :logged_checkout ])).to eq(logged_checkout: { "1" => { "on" => 2, "off" => 0 } })
    end

    it "records the fallthrough a unit outside the percentage is served" do
      outside = account_id("logged_gates", 1_000, inside: false)
      with_rule(:logged_gates, percentage: 1_000, rollout: :on, fallthrough: :sensor)
      expect(StandardFlags.mode(:logged_gates, for: for_account(outside))).to be_sensor
      expect(rows(:logged_gates)).to eq([ [ outside.to_s, "sensor", 1 ] ])
    end

    it "records nothing for a unit outside a non-sticky experiment's percentage" do
      with_rule(:checkout_copy, variants: { "control" => 5_000, "short" => 5_000, "long" => 0 }, percentage: 0)
      expect(StandardFlags.evaluate(:checkout_copy, for: for_account(1))).to have_attributes(value: "control", reason: "DEFAULT", exposure: nil)
      expect(store.exposure_rows).to be_empty
    end

    it "re-hashes a non-sticky experiment and replaces the unit's row" do
      with_rule(:checkout_copy, variants: { "control" => 0, "short" => 10_000, "long" => 0 })
      StandardFlags.variant(:checkout_copy, for: for_account(1))
      with_rule(:checkout_copy, variants: { "control" => 0, "short" => 0, "long" => 10_000 })
      expect(StandardFlags.evaluate(:checkout_copy, for: for_account(1))).to have_attributes(value: "long", exposure: :fresh)
      expect(rows(:checkout_copy)).to eq([ [ "1", "long", 1 ] ])
    end

    it "reads a non-sticky claim another writer already made as existing" do
      with_rule(:logged_checkout, percentage: 10_000)
      allow(store).to receive(:claim_exposures).and_return({})
      expect(StandardFlags.evaluate(:logged_checkout, for: for_account(1))).to have_attributes(value: true, exposure: :existing)
    end

    it "serves the fail value when a non-sticky flag's row can't be read" do
      with_rule(:logged_checkout, percentage: 10_000)
      allow(store).to receive(:exposures).and_raise(StandardFlags::Runtime::StoreError, "exposure lookup failed: PG::ConnectionBad")
      expect(StandardFlags.peek(:logged_checkout, for: for_account(1))).to have_attributes(value: true, exposure: nil)
      expect(StandardFlags.evaluate(:logged_checkout, for: for_account(1))).to have_attributes(value: false, reason: "ERROR", error_code: "GENERAL")
    end
  end

  describe "failures", registry: registry do
    before { with_rule(:home_hero, variants: weights) }

    let(:id) { account_hashed_to("savings") }

    it "serves the fail value when the claim can't be written, reported once, for the rest of the unit of work" do
      reported = []
      StandardFlags.config.error_reporter = ->(error, context) { reported << [ error.message, context ] }
      error = StandardFlags::Runtime::StoreError.new("exposure write failed: PG::ReadOnlySqlTransaction", cause_class: "PG::ReadOnlySqlTransaction")
      allow(store).to receive(:claim_exposures).and_raise(error)
      results = unit_of_work do
        [ StandardFlags.evaluate(:home_hero, for: for_account(id)), StandardFlags.peek(:home_hero, for: for_account(id)),
          StandardFlags.evaluate(:home_hero, for: for_account(id)) ]
      end
      expect(results.map { |e| [ e.value, e.reason, e.error_code, e.exposure ] }).to all(eq([ "control", "ERROR", "GENERAL", nil ]))
      unit_of_work { StandardFlags.evaluate(:home_hero, for: for_account(id)) }
      expect(reported).to eq([ [ "exposure write failed: PG::ReadOnlySqlTransaction", { runtime: "exposure_write" } ] ])
    end

    it "serves the fail value when the sticky read fails, without the unit key in the report" do
      reported = []
      StandardFlags.config.error_reporter = ->(error, _context) { reported << error.message }
      allow(store).to receive(:exposures).and_raise(ArgumentError, "bad key #{id}")
      expect(StandardFlags.evaluate(:home_hero, for: for_account(id))).to have_attributes(value: "control", reason: "ERROR", error_code: "GENERAL")
      expect(reported).to eq([ "exposures failed: ArgumentError" ])
      expect(store.exposure_rows).to be_empty
    end

    it "serves the winner's value when another writer claimed the unit first" do
      allow(store).to receive(:claim_exposures).and_wrap_original do |original, **args|
        store.put_exposure(:home_hero, unit: :account, unit_key: id.to_s, value: "privacy")
        original.call(**args)
      end
      results = unit_of_work { [ StandardFlags.evaluate(:home_hero, for: for_account(id)), StandardFlags.peek(:home_hero, for: for_account(id)) ] }
      expect(results.first).to have_attributes(value: "privacy", reason: "SPLIT", rule_id: "variants", exposure: :existing)
      expect(results.last).to have_attributes(value: "privacy", exposure: nil)
      expect(rows).to eq([ [ id.to_s, "privacy", 1 ] ])
    end

    it "serves the winner to every context of a unit in a lost batch claim, peeks included" do
      ios = for_account(id, client: { platform: "ios" })
      android = for_account(id, client: { platform: "android" })
      allow(store).to receive(:claim_exposures).and_wrap_original do |original, **args|
        store.put_exposure(:home_hero, unit: :account, unit_key: id.to_s, value: "privacy")
        original.call(**args)
      end
      unit_of_work do
        found = StandardFlags.evaluations(:home_hero, for: [ ios, android ])
        expect(found.values.map(&:value)).to eq(%w[privacy privacy])
        expect([ StandardFlags.peek(:home_hero, for: ios).value, StandardFlags.peek(:home_hero, for: android).value ])
          .to eq(%w[privacy privacy])
      end
    end

    it "serves the fail value when the winner's row can't be read back, or holds a value the flag can't take" do
      allow(store).to receive(:claim_exposures).and_return({})
      expect(StandardFlags.evaluate(:home_hero, for: for_account(id))).to have_attributes(value: "control", error_code: "GENERAL")
      store.put_exposure(:home_hero, unit: :account, unit_key: "7", value: "retired")
      allow(StandardFlags::Runtime).to receive(:exposures_of).and_return([])
      expect(StandardFlags.evaluate(:home_hero, for: for_account(7))).to have_attributes(value: "control", error_code: "GENERAL")
    end
  end

  describe "StandardFlags.variants", registry: registry do
    it "answers many units with one exposure read and one claim, matching single reads" do
      with_rule(:home_hero, variants: weights)
      store.put_exposure(:home_hero, unit: :account, unit_key: "3", value: "privacy")
      accounts = (1..6).map { |id| account(id) }
      answers = StandardFlags.variants(:home_hero, for: accounts + [ account(1) ])
      expect(answers.keys).to eq(accounts)
      expect(answers[account(3)]).to eq("privacy")
      expect(store.reads.values_at(:exposures, :claim_exposures, :memberships)).to eq([ 1, 1, 0 ])
      expect(accounts.to_h { |a| [ a, StandardFlags.variant(:home_hero, for: { account: a }) ] }).to eq(answers)
      expect(store.exposure_rows.size).to eq(6)
    end

    it "adds one membership read when the rule has members, and evaluations carry each exposure" do
      with_rule(:home_hero, variants: weights)
      with_members(:home_hero, account(2), value: "savings")
      store.put_exposure(:home_hero, unit: :account, unit_key: "3", value: "privacy")
      found = StandardFlags.evaluations(:home_hero, for: [ 1, 2, 3 ].map { |id| account(id) })
      expect(found.values.map(&:exposure)).to eq([ :fresh, nil, :existing ])
      expect(store.reads.values_at(:memberships, :exposures, :claim_exposures)).to eq([ 1, 1, 1 ])
    end

    it "takes unit keys, reuses claims made earlier in the unit of work, and answers flags without a unit" do
      with_rule(:home_hero, variants: weights)
      unit_of_work do
        first = StandardFlags.evaluate(:home_hero, for: for_account(1))
        found = StandardFlags.evaluations(:home_hero, for: %w[1 2])
        expect(found["1"]).to eq(first.with(exposure: :existing))
        expect(found["2"].exposure).to eq(:fresh)
      end
      expect(store.reads[:claim_exposures]).to eq(2)
      expect(StandardFlags.variants(:global_banner, for: [ 1, 2 ])).to eq(1 => "off", 2 => "off")
    end

    it "raises for an unknown key when strict, and answers nil when not" do
      expect { StandardFlags.variants(:nope, for: [ 1 ]) }.to raise_error(StandardFlags::UnknownFlag)
      StandardFlags.config.strict = false
      expect(StandardFlags.variants(:nope, for: [ 1 ])).to eq(1 => nil)
    end

    it "fails every unit of a claim that can't be written" do
      with_rule(:home_hero, variants: weights)
      allow(store).to receive(:claim_exposures).and_raise(StandardFlags::Runtime::StoreError, "exposure write failed: X")
      expect(StandardFlags.variants(:home_hero, for: [ 1, 2 ]).values).to eq(%w[control control])
    end

    it "reads each unit alone when the batch exposure read fails" do
      with_rule(:home_hero, variants: weights)
      calls = 0
      allow(store).to receive(:exposures).and_wrap_original do |original, *args|
        calls += 1
        raise StandardFlags::Runtime::StoreError, "exposure lookup failed: X" if calls == 1

        original.call(*args)
      end
      expect(StandardFlags.variants(:home_hero, for: [ 1, 2 ]).values).to eq([ hashed("1"), hashed("2") ])
      expect(calls).to eq(3)
    end

    it "takes Contexts and Hashes as given, preloading through the unit's own from:" do
      order = Struct.new(:id, :account)
      define_flags do
        unit :account, from: ->(ctx) { ctx.order&.account }
        experiment :home_hero, owner: "growth", variants: %w[control savings privacy], unit: :account
      end
      with_rule(:home_hero, variants: weights)
      first = StandardFlags::Context.new(actors: { order: order.new(1, account(1)) })
      second = { order: order.new(2, account(2)) }
      answers = StandardFlags.variants(:home_hero, for: [ first, second ])
      expect(answers).to eq(first => hashed("1"), second => hashed("2"))
      expect(store.reads.values_at(:exposures, :claim_exposures)).to eq([ 1, 1 ])
      expect(answers[first]).to eq(StandardFlags.variant(:home_hero, for: first))
    end

    it "samples evaluate events like single reads" do
      StandardFlags.config.evaluate_sample_rate = 1
      with_rule(:home_hero, variants: weights)
      events = []
      callback = ->(*, payload) { events << payload[:key] }
      ActiveSupport::Notifications.subscribed(callback, "evaluate.standard_flags") { StandardFlags.variants(:home_hero, for: [ 1, 2, 3 ]) }
      expect(events).to eq(%i[home_hero home_hero home_hero])
    end

    context "with two contexts for one unit serving different values" do
      before do
        StandardFlags.config.client_platforms = %w[ios android]
        define_flags do
          unit :account, from: ->(ctx) { ctx.account }
          flag :split_checkout, owner: "payments", remove_by: "2027-01-01", final: true, unit: :account, log_exposure: true,
                                expose: [ :web ], platform_default: { ios: true }
        end
        with_rule(:split_checkout, percentage: 0)
      end

      let(:ios) { for_account(1, client: { platform: "ios" }) }
      let(:android) { for_account(1, client: { platform: "android" }) }

      it "records each value in order, as consecutive single reads would" do
        found = StandardFlags.evaluations(:split_checkout, for: [ ios, android ])
        expect(found.values.map { |e| [ e.value, e.exposure ] }).to eq([ [ true, :fresh ], [ false, :fresh ] ])
        expect(rows(:split_checkout)).to eq([ [ "1", "off", 1 ] ])
        expect(store.exposure_counts([ :split_checkout ])).to eq(split_checkout: { "1" => { "on" => 0, "off" => 1 } })
      end

      it "re-records a value the unit held before the batch moved it" do
        store.put_exposure(:split_checkout, unit: :account, unit_key: "1", value: "off")
        found = StandardFlags.evaluations(:split_checkout, for: [ ios, android ])
        expect(found.values.map(&:exposure)).to eq(%i[fresh fresh])
        expect(rows(:split_checkout)).to eq([ [ "1", "off", 1 ] ])
        expect(store.exposure_counts([ :split_checkout ])).to eq(split_checkout: { "1" => { "on" => 0, "off" => 1 } })
      end
    end

    it "skips units whose key lambda raises, leaving them to read alone" do
      define_flags do
        unit :account, from: ->(ctx) { ctx.account }, key: ->(account) { account.id }
        experiment :home_hero, owner: "growth", variants: %w[control savings privacy], unit: :account
      end
      with_rule(:home_hero, variants: weights)
      expect(StandardFlags.variants(:home_hero, for: [ account("1"), :broken ]).values).to eq([ hashed("1"), "control" ])
    end
  end

  describe "the log_exposure matcher", registry: registry do
    before { with_rule(:home_hero, variants: weights) }

    let(:id) { account_hashed_to("savings") }

    it "matches fresh claims, by key, value and count" do
      expect { StandardFlags.variant(:home_hero, for: for_account(id)) }.to log_exposure(:home_hero)
      expect { StandardFlags.variant(:home_hero, for: for_account(id)) }.not_to log_exposure(:home_hero)
      other = account_hashed_to("privacy")
      expect { StandardFlags.variant(:home_hero, for: for_account(other)) }.to log_exposure(:home_hero, value: "privacy").times(1)
      expect { StandardFlags.peek(:home_hero, for: for_account(account_hashed_to("control"))) }.not_to log_exposure(:home_hero)
    end

    it "explains a mismatch" do
      matcher = log_exposure(:home_hero, value: "control")
      expect(matcher.matches?(-> { StandardFlags.variant(:home_hero, for: for_account(id)) })).to be(false)
      expect(matcher.failure_message)
        .to eq(%(expected the block to log an exposure of :home_hero to "control", but it logged 0 (exposures: :home_hero = "savings")))
      expect(matcher.description).to eq(%(log an exposure of :home_hero to "control"))
      empty = log_exposure(:home_hero).times(2)
      expect(empty.matches?(-> { })).to be(false)
      expect(empty.failure_message).to end_with("but it logged 0 (no exposures at all)")
    end

    it "explains a negated mismatch, and refuses a count with not_to" do
      negated = log_exposure(:home_hero)
      expect(negated.does_not_match?(-> { StandardFlags.variant(:home_hero, for: for_account(account_hashed_to("privacy"))) })).to be(false)
      expect(negated.failure_message_when_negated).to eq("expected the block not to log an exposure of :home_hero, but it logged 1")
      expect { log_exposure(:home_hero).times(1).does_not_match?(-> { }) }.to raise_error(ArgumentError, /not supported with not_to/)
    end
  end

  describe "reconcile, purge and retention", registry: registry do
    before { with_rule(:home_hero, variants: weights) }

    it "rebuilds counts that drifted from the ledger" do
      StandardFlags.variant(:home_hero, for: for_account(1))
      store.instance_variable_get(:@exposure_counts)[store.rule(:home_hero).id] = { "1" => { "savings" => 9 } }
      changed = StandardFlags::Runtime.reconcile_exposures!([ :home_hero ])
      expect(changed).to eq([ [ :home_hero, { "1" => { "savings" => 9 } }, { "1" => { hashed("1") => 1 } } ] ])
      expect(StandardFlags::Runtime.reconcile_exposures!).to eq([])
      expect(described_class.render_reconciled(changed)).to eq(%(home_hero: {"1":{"savings":9}} -> {"1":{"#{hashed('1')}":1}}))
      expect(described_class.render_reconciled([])).to eq("exposure counts match the ledger")
    end

    context "with old exposures" do
      let(:copy_weights) { { "control" => 5_000, "short" => 5_000, "long" => 0 } }

      before do
        with_rule(:checkout_copy, variants: copy_weights)
        old = Time.now.utc - (40 * 86_400)
        store.put_exposure(:home_hero, unit: :account, unit_key: "1", value: "savings", exposed_at: old)
        store.put_exposure(:checkout_copy, unit: :account, unit_key: "1", value: "short", exposed_at: old)
        store.put_exposure(:checkout_copy, unit: :account, unit_key: "2", value: "short")
      end

      it "purges nothing without a retention, and never a running rule's exposures" do
        expect(StandardFlags::Runtime.purge_exposures!).to eq({})
        StandardFlags.config.exposure_retention = 30 * 86_400
        expect(StandardFlags::Runtime.purge_exposures!).to eq({})
        expect(store.exposure_rows.size).to eq(3)
      end

      it "purges a stopped rule's old exposures, per flag with a callable, and recounts" do
        with_rule(:home_hero, status: :stopped, stop: "savings", variants: weights)
        with_rule(:checkout_copy, status: :stopped, stop: "short", variants: copy_weights)
        StandardFlags.config.exposure_retention = ->(key) { key == :home_hero ? nil : 30 * 86_400 }
        expect(StandardFlags::Runtime.purge_exposures!).to eq(checkout_copy: 1)
        expect(rows(:home_hero).size).to eq(1)
        expect(rows(:checkout_copy)).to eq([ [ "2", "short", 1 ] ])
        expect(store.exposure_counts([ :checkout_copy ])).to eq(checkout_copy: { "1" => { "short" => 1 } })
      end

      it "never purges a paused rule's exposures, since it may resume" do
        with_rule(:home_hero, status: :paused, variants: weights)
        with_rule(:checkout_copy, status: :paused, variants: copy_weights)
        StandardFlags.config.exposure_retention = 0
        expect(StandardFlags::Runtime.purge_exposures!).to eq({})
        expect(store.purge_exposures(home_hero: Time.now.utc, checkout_copy: Time.now.utc)).to eq({})
        expect(store.exposure_rows.size).to eq(3)
      end
    end

    it "renders what purge did" do
      expect(described_class.render_purged(checkout_copy: 1)).to eq("checkout_copy: 1 exposures deleted")
      expect(described_class.render_purged({})).to start_with("no exposures to purge")
    end

    it "checks config.exposure_retention" do
      expect { StandardFlags.config.exposure_retention = -1 }.to raise_error(ArgumentError, /exposure_retention/)
      expect { StandardFlags.config.exposure_retention = "1 day" }.to raise_error(ArgumentError, /exposure_retention/)
      StandardFlags.config.exposure_retention = 0
      expect(StandardFlags.config.exposure_retention).to eq(0)
    end

    it "runs from the rake tasks" do
      StandardFlags.variant(:home_hero, for: for_account(1))
      expect { RakeTasks.invoke("flags:exposures:reconcile") }.to output("exposure counts match the ledger\n").to_stdout
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("KEYS").and_return("home_hero, checkout_copy")
      expect(StandardFlags::Runtime).to receive(:reconcile_exposures!).with(%w[home_hero checkout_copy]).and_call_original
      expect { RakeTasks.invoke("flags:exposures:reconcile") }.to output(/match the ledger/).to_stdout
      expect { RakeTasks.invoke("flags:exposures:purge") }.to output(/no exposures to purge/).to_stdout
    end

    it "runs from PurgeJob" do
      StandardFlags.config.exposure_retention = 0
      with_rule(:home_hero, status: :stopped, stop: "savings", variants: weights)
      store.put_exposure(:home_hero, unit: :account, unit_key: "1", value: "savings", exposed_at: Time.now.utc - 1)
      StandardFlags::PurgeJob.perform_now
      expect(store.exposure_rows).to be_empty
    end
  end

  describe "stores", registry: registry do
    it "treats a store whose check raises as keeping no ledger" do
      with_rule(:home_hero, variants: weights)
      allow(store).to receive(:exposures?).and_raise(IOError)
      expect(StandardFlags::Runtime.exposures?).to be(false)
      expect(StandardFlags.evaluate(:home_hero, for: for_account(1)).exposure).to be_nil
    end

    it "warns about a store without the ledger only when a flag logs exposures" do
      StandardFlags::Testing.reset!
      StandardFlags.config.runtime_rules = true
      StandardFlags.config.runtime_store = RuntimeHelpers::RawStore.new
      expect(StandardFlags::Runtime.status[:warnings]).to include(a_string_starting_with("the store keeps no exposure ledger"))
      define_flags { flag :plain, owner: "o", remove_by: "2027-01-01", final: true }
      expect(StandardFlags::Runtime.status[:warnings]).to be_empty
    end

    it "refuses every ledger call on a store that doesn't keep one" do
      base = StandardFlags::Runtime::Store.new
      expect(base.exposures?).to be(false)
      calls = [ -> { base.exposures(:account, [ "1" ], [ 1 ]) }, -> { base.exposure_counts([ :x ]) }, -> { base.reconcile_exposures },
                -> { base.purge_exposures({}) },
                -> { base.claim_exposures(rule_id: 1, epoch: 1, unit: :account, entries: [], replace: false) },
                -> { base.import_exposures(rule_id: 1, epoch: 1, unit: :account, dry_run: true) } ]
      calls.each { |call| expect(&call).to raise_error(StandardFlags::Runtime::StoreError, /does not keep exposures/) }
    end
  end

  describe "privacy and notifications", registry: registry do
    it "keeps unit keys out of inspect and of the exposure event" do
      exposure = StandardFlags::Runtime::Exposure.new(rule_id: 1, epoch: 1, unit: "phone", unit_key: "+15550100001", value: "on")
      expect("#{exposure.inspect} #{exposure}").not_to include("+15550100001")
      expect(PP.pp(exposure, +"")).not_to include("+15550100001")
      candidate = StandardFlags::Runtime::Candidate.new(rule_id: 1, key: :x, epoch: 1, unit: :phone, unit_key: "+15550100001",
                                                         value: "on", sticky: true, existing: false)
      expect("#{candidate.inspect} #{candidate}").not_to include("+15550100001")

      with_rule(:home_hero, variants: weights)
      events = []
      callback = ->(*, payload) { events << payload }
      ActiveSupport::Notifications.subscribed(callback, "exposure.standard_flags") { StandardFlags.variant(:home_hero, for: for_account(1)) }
      expect(events).to eq([ { key: :home_hero, unit: :account, value: hashed("1"), epoch: 1 } ])
    end

    it "logs exposures at debug and reconcile and purge at info" do
      logger = StandardFlags::Notifiers::Logger.new(Logger.new(nil))
      expect(logger.call("exposure.standard_flags", { key: :home_hero, unit: :account, value: "savings", epoch: 1 }))
        .to eq(%(exposure of :home_hero (account) to "savings" in epoch 1))
      expect(logger.call("exposures_reconciled.standard_flags", { rules: 2 })).to eq("reconciled exposure counts (2 rules corrected)")
      expect(logger.call("exposures_purged.standard_flags", { rules: 1, deleted: 4 }))
        .to eq("purged 4 exposures past config.exposure_retention (1 rules)")
    end
  end
end
