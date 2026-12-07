require "spec_helper"

RSpec.describe "experiment surfaces", registry: OperationHelpers::REGISTRY do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }
  let(:weights) { { "control" => 3_400, "savings" => 3_300, "privacy" => 3_300 } }
  let(:ops) { StandardFlags::Operations }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
  end

  # A rule created by an operation gets a random salt, so an example that
  # hashes units and then asserts a sample ratio status would fail now and
  # then (about 0.1% of runs at the 0.001 alarm). Those examples seed the
  # rule with a fixed salt, chosen so each of their checks passes
  # comfortably (every p > 0.25).
  def fixed_salt!
    store.put_rule(:home_hero, salt: "home-hero-fixed")
  end

  def start_split(split = weights)
    op!(ops::SetVariants, :home_hero, weights: split)
    op!(ops::Start, :home_hero)
  end

  def ask(id)
    StandardFlags.variant(:home_hero, for: for_account(id))
  end

  def history(key = :home_hero)
    store.rule(key).weight_history
  end

  def tool(name, args = {})
    StandardFlags::MCP.tool(name).call(args, actor: system_actor)
  end

  describe "SetWeights" do
    it "changes the split, keeps exposed units' variants, and starts a weight history period" do
      start_split
      before = (1..50).to_h { |id| [ id, ask(id) ] }
      result = op!(ops::SetWeights, :home_hero, weights: { "control" => 0, "savings" => 0, "privacy" => 10_000 })
      expect(result.value).to include(epoch: 1)
      expect((1..50).to_h { |id| [ id, ask(id) ] }).to eq(before)
      expect(ask(51)).to eq("privacy")
      expect(history.map { |entry| entry["weights"] }).to eq([ weights, { "control" => 0, "savings" => 0, "privacy" => 10_000 } ])
      expect(history.map { |entry| entry["epoch"] }).to eq([ 1, 1 ])
    end

    it "keeps the variant set fixed, and refuses a first split or a non-experiment" do
      expect(op(ops::SetWeights, :home_hero, weights: weights)).to have_attributes(code: :invalid, errors: [ a_string_including("SetVariants") ])
      start_split({ "control" => 5_000, "savings" => 5_000 })
      expect(op(ops::SetWeights, :home_hero, weights: weights).errors.first).to include("variant set is fixed")
      expect(op(ops::SetWeights, :home_hero, weights: { "control" => 5_000, "privacy" => 5_000 }).code).to eq(:invalid)
      expect(op(ops::SetWeights, :home_hero, weights: { "control" => 6_000, "savings" => 5_000 }).errors.first).to include("sum")
      expect(op(ops::SetWeights, :strict_gates, weights: { "off" => 10_000 }).errors.first).to include("not an experiment")
    end

    it "warns that a sticky: false experiment hashes its exposed units again" do
      define_flags do
        instance_eval(&OperationHelpers::REGISTRY)
        experiment :loose_copy, owner: "growth", variants: %w[control long], unit: :account, sticky: false
      end
      op!(ops::SetVariants, :loose_copy, weights: { "control" => 5_000, "long" => 5_000 })
      op!(ops::Start, :loose_copy)
      result = op!(ops::SetWeights, :loose_copy, weights: { "control" => 1_000, "long" => 9_000 })
      expect(result.warnings).to include(a_string_including("sticky: false"))
    end

    it "needs flags:ramp" do
      StandardFlags.config.authorize = ->(_actor, scope, _key) { scope != "flags:ramp" }
      expect(OperationHelpers::Ops::SetWeights.scope).to eq("flags:ramp")
      expect(op(ops::SetWeights, :home_hero, weights: weights).code).to eq(:unauthorized)
    end
  end

  describe "Stop, Start and Restart" do
    it "keeps the epoch across Stop and Start, so a restart finds the same units" do
      start_split
      before = (1..20).to_h { |id| [ id, ask(id) ] }
      op!(ops::SetWeights, :home_hero, weights: { "control" => 10_000, "savings" => 0, "privacy" => 0 })
      op!(ops::Stop, :home_hero, serve: "control")
      expect(ask(3)).to eq("control")
      expect(op(ops::Start, :home_hero).code).to eq(:invalid) # a stopped rule can't Start
      result = op!(ops::Restart, :home_hero)
      expect(result.value).to include(fresh: false, epoch: 1)
      expect((1..20).to_h { |id| [ id, ask(id) ] }).to eq(before)
    end

    it "restarts fresh: a new epoch and salt, audited" do
      start_split
      salt = store.rule(:home_hero).salt
      op!(ops::Pause, :home_hero)
      result = nil
      events = events_during { result = op!(ops::Restart, :home_hero, fresh: true) }
      rule = store.rule(:home_hero)
      expect([ rule.status, rule.exposure_epoch, rule.salt == salt ]).to eq([ "running", 2, false ])
      expect(result.value).to include(fresh: true, epoch: 2)
      expect(events.first).to match([ "standard_flags.flag.restarted", hash_including(fresh: true, epoch: 2) ])
      expect(events.first.last.values_at(:before, :after).map { |state| state[:exposure_epoch] }).to eq([ 1, 2 ])
    end

    it "hashes every unit again after a fresh restart, keeping the old epoch's exposures apart" do
      start_split
      (1..30).each { |id| ask(id) }
      op!(ops::Pause, :home_hero)
      op!(ops::Restart, :home_hero, fresh: true)
      expect(StandardFlags.evaluate(:home_hero, for: for_account(1)).exposure).to eq(:fresh)
      expect(history.last).to include("epoch" => 2, "weights" => weights)
      expect(StandardFlags::Exposures.counts(:home_hero, epoch: 1).values.sum).to eq(30)
      expect(StandardFlags::Exposures.counts(:home_hero).values.sum).to eq(1)
    end

    it "refuses a draft or running rule, a flag that records no exposures, and a non-boolean fresh" do
      op!(ops::SetVariants, :home_hero, weights: weights)
      expect(op(ops::Restart, :home_hero).errors.first).to include("draft")
      op!(ops::Start, :home_hero)
      expect(op(ops::Restart, :home_hero, fresh: true).errors.first).to include("running")
      op!(ops::Pause, :home_hero)
      expect(op(ops::Restart, :home_hero, fresh: "yes").errors.first).to include("fresh must be")
      expect(op(ops::Restart, :new_checkout).errors.first).to include("records no exposures")
    end
  end

  describe "a fixed variant set" do
    it "refuses SetVariants once the epoch has exposures, so an exposed split changes only through SetWeights" do
      op!(ops::SetVariants, :home_hero, weights: weights)
      op!(ops::Start, :home_hero)
      op!(ops::SetVariants, :home_hero, weights: { "control" => 5_000, "savings" => 5_000 }) # nothing exposed yet
      (1..30).each { |id| ask(id) }
      expect(op(ops::SetVariants, :home_hero, weights: weights).errors.first).to include("exposures in epoch 1", "SetWeights")
      expect(op(ops::SetVariants, :home_hero, weights: {}).code).to eq(:invalid)
      op!(ops::Stop, :home_hero, serve: "control")
      expect(op(ops::SetVariants, :home_hero, weights: weights).code).to eq(:invalid)
      expect(history.size).to eq(2)
    end

    it "starts a new epoch with a new split through Restart(fresh: true, weights:)" do
      start_split({ "control" => 5_000, "savings" => 5_000 })
      (1..10).each { |id| ask(id) }
      op!(ops::Pause, :home_hero)
      expect(op(ops::Restart, :home_hero, weights: weights).errors.first).to include("fresh: true")
      result = op!(ops::Restart, :home_hero, fresh: true, weights: weights)
      expect(result.value).to include(fresh: true, epoch: 2)
      expect(store.rule(:home_hero).weights).to eq(weights)
      expect(history.last).to include("epoch" => 2, "weights" => weights)
      expect(op(ops::Restart, :home_hero, fresh: true, weights: { "nope" => 10_000 }).code).to eq(:invalid)
    end

    it "keeps an exposed experiment's variant set when Restore would change it" do
      start_split
      (1..10).each { |id| ask(id) }
      notes = []
      past = store.rule(:home_hero).audit_state.merge(variant_weights: { "control" => 10_000 }).transform_keys(&:to_s)
      plan = StandardFlags::Operations::Restore.new(at: Time.now.utc, reason: "x", keys: nil, apply: false, actor: system_actor,
                                                    registry: StandardFlags.registry, trail: nil, now: Time.now.utc)
                                               .send(:rule_plan, :home_hero, past, store.rule(:home_hero), notes)
      expect(plan.attributes).not_to have_key(:variant_weights)
      expect(notes).to include(a_string_including("variant set"))
    end
  end

  describe "Restart after a purge" do
    before do
      StandardFlags.config.exposure_retention = 0
      start_split({ "control" => 5_000, "savings" => 5_000 })
    end

    it "refuses to restart in the same epoch when the purged units' weights changed, rather than hash them again" do
      (1..40).each { |id| ask(id) }
      op!(ops::SetWeights, :home_hero, weights: { "control" => 0, "savings" => 10_000 })
      op!(ops::Stop, :home_hero, serve: "control")
      expect(StandardFlags::Runtime.purge_exposures!(now: Time.now.utc + 1)).to eq(home_hero: 40)
      result = op(ops::Restart, :home_hero)
      expect(result).to have_attributes(code: :invalid, errors: [ a_string_including("purged", "fresh: true") ])
      expect(StandardFlags::Exposures.srm(:home_hero)[:periods].size).to eq(2) # the purge mark is not a period
    end

    it "refuses to restart in the same epoch when the percentage was lowered since units were exposed" do
      (1..40).each { |id| ask(id) }
      op!(ops::Stop, :home_hero, serve: "control")
      StandardFlags::Runtime.purge_exposures!(now: Time.now.utc + 1)
      op!(ops::Ramp, :home_hero, bps: 1_000)
      result = op(ops::Restart, :home_hero) # was allowed: 10% would leave most purged units outside, on the code default
      expect(result).to have_attributes(code: :invalid, errors: [ a_string_including("purged", "percentage", "10000", "fresh: true") ])
      expect(history.last).to include("epoch" => 1, "percentage_bps" => 1_000, "previous_bps" => nil)
      expect(StandardFlags::Exposures.srm(:home_hero)[:periods].size).to eq(1) # a percentage mark is not a period
      op!(ops::Ramp, :home_hero, bps: 10_000)
      op!(ops::Restart, :home_hero)
    end

    it "restarts in the same epoch after the percentage was raised, and every unit exposed before keeps its variant" do
      define_flags do
        instance_eval(&OperationHelpers::REGISTRY)
        experiment :ramped_copy, owner: "growth", variants: %w[control long], unit: :account
      end
      op!(ops::SetVariants, :ramped_copy, weights: { "control" => 5_000, "long" => 5_000 })
      op!(ops::Ramp, :ramped_copy, bps: 5_000) # a draft serves nobody, so this leaves no mark
      op!(ops::Start, :ramped_copy)
      ask = ->(id) { StandardFlags.variant(:ramped_copy, for: for_account(id)) }
      exposed = (1..80).each { |id| ask.call(id) } && store.exposure_rows(:ramped_copy).to_h { |row| [ row.unit_key, row.value ] }
      op!(ops::Stop, :ramped_copy, serve: "control")
      StandardFlags::Runtime.purge_exposures!(now: Time.now.utc + 1)
      op!(ops::Ramp, :ramped_copy, bps: 8_000)
      expect(store.rule(:ramped_copy).percentage_peak).to eq(8_000)
      op!(ops::Restart, :ramped_copy)
      expect([ exposed.size.between?(1, 79), exposed.keys.to_h { |id| [ id, ask.call(id) ] } ]).to eq([ true, exposed ])
    end

    it "restarts in the same epoch when the weights never changed, and units keep their variants" do
      before = (1..40).to_h { |id| [ id, ask(id) ] }
      op!(ops::Stop, :home_hero, serve: "control")
      StandardFlags::Runtime.purge_exposures!(now: Time.now.utc + 1)
      op!(ops::Restart, :home_hero)
      expect((1..40).to_h { |id| [ id, ask(id) ] }).to eq(before)
    end
  end

  describe "a declared bucketing salt" do
    it "is never replaced by a fresh restart" do
      define_flags do
        instance_eval(&OperationHelpers::REGISTRY)
        experiment :migrated_copy, owner: "growth", variants: %w[control long], unit: :account,
                                   bucketing: { version: 1, salt: "migrated-copy" }
      end
      op!(ops::SetVariants, :migrated_copy, weights: { "control" => 5_000, "long" => 5_000 })
      op!(ops::Start, :migrated_copy)
      op!(ops::Pause, :migrated_copy)
      expect(op(ops::Restart, :migrated_copy, fresh: true).errors.first).to include("bucketing:")
      expect(store.rule(:migrated_copy)).to have_attributes(salt: "migrated-copy", exposure_epoch: 1)
      op!(ops::Restart, :migrated_copy)
    end
  end

  describe "SetDescription and audit state" do
    it "sets, trims, clears and limits the description, which audit rows record with the epoch" do
      result = op!(ops::SetDescription, :home_hero, description: "  Hero copy test  ")
      expect(result.value[:rule]).to include(description: "Hero copy test", exposure_epoch: 1)
      op!(ops::SetDescription, :home_hero, description: "")
      expect(store.rule(:home_hero).description).to be_nil
      expect(op(ops::SetDescription, :home_hero, description: "x" * 2_001).errors.first).to include("longer than 2000")
      expect(op(ops::SetDescription, :home_hero, description: 7).errors.first).to include("String or nil")
    end

    it "is refused by a store without the experiment columns" do
      allow(store).to receive(:experiment_columns?).and_return(false)
      expect(op(ops::SetDescription, :home_hero, description: "x").errors.first).to include("run bin/rails g standard_flags:migrations")
      start_split
      expect(history).to eq([])
    end

    it "notes a fresh restart Restore can't undo" do
      start_split
      at = Time.now.utc
      op!(ops::Pause, :home_hero)
      op!(ops::Restart, :home_hero, fresh: true)
      past = store.rule(:home_hero).audit_state.merge(exposure_epoch: 1).transform_keys(&:to_s)
      notes = []
      StandardFlags::Operations::Restore.new(at: at, reason: "x", keys: nil, apply: false, actor: system_actor,
                                             registry: StandardFlags.registry, trail: nil, now: Time.now.utc)
                                        .send(:rule_plan, :home_hero, past, store.rule(:home_hero), notes)
      expect(notes).to include(a_string_including("exposure epoch differs"))
    end
  end

  describe "readout hooks" do
    before { start_split({ "control" => 5_000, "savings" => 5_000 }) }

    it "lists exposures per epoch" do
      (1..10).each { |id| ask(id) }
      expect(StandardFlags::Exposures.for(:home_hero).size).to eq(10)
      expect(StandardFlags::Exposures.for(:home_hero, epoch: 7)).to be_empty
      expect(StandardFlags::Exposures.for(:home_hero, epoch: nil).map(&:epoch).uniq).to eq([ 1 ])
      expect { StandardFlags::Exposures.for(:new_checkout) }.to raise_error(ArgumentError, /no stored rule/)
    end

    it "counts exposures in a window, from the ledger" do
      (1..10).each { |id| ask(id) }
      later = Time.now.utc + 3_600
      expect(StandardFlags::Exposures.counts(:home_hero).values.sum).to eq(10)
      expect(StandardFlags::Exposures.counts(:home_hero, since: later)).to eq({})
      expect(StandardFlags::Exposures.counts(:home_hero, before: later).values.sum).to eq(10)
      expect(StandardFlags::Exposures.counts(:new_checkout)).to eq({})
    end

    it "says which values a unit was exposed to, for funnel stamping" do
      define_flags do
        instance_eval(&OperationHelpers::REGISTRY)
        flag :logged_checkout, owner: "p", remove_by: "2027-01-01", final: true, unit: :account, log_exposure: true
      end
      store.put_rule(:logged_checkout, status: :running, percentage_bps: 10_000)
      variant = ask(4)
      StandardFlags.on?(:logged_checkout, for: for_account(4))
      store.put_exposure(:home_hero, unit: :account, unit_key: "4", value: "privacy", epoch: 9)
      expect(StandardFlags::Exposures.exposed_values(unit: :account, unit_key: 4)).to eq(home_hero: variant, logged_checkout: true)
      op!(ops::Stop, :home_hero, serve: "control")
      expect(StandardFlags::Exposures.exposed_values(unit: :account, unit_key: "4")).to include(home_hero: variant)
      expect(StandardFlags::Exposures.exposed_values(unit: :account, unit_key: "5")).to eq({})
      expect(StandardFlags::Exposures.exposed_values(unit: :phone, unit_key: "5")).to eq({})
      store.put_exposure(:home_hero, unit: :account, unit_key: "6", value: "retired")
      expect(StandardFlags::Exposures.exposed_values(unit: :account, unit_key: "6")).to eq({})
    end
  end

  describe "the sample ratio check" do
    it "doesn't test a log_exposure flag, whose ledger also holds the units outside its split" do
      define_flags do
        instance_eval(&OperationHelpers::REGISTRY)
        mode :logged_gates, owner: "platform", preset: :sensor, unit: :account, log_exposure: true
      end
      op!(ops::SetVariants, :logged_gates, weights: { "sensor" => 5_000, "on" => 5_000 })
      op!(ops::Ramp, :logged_gates, bps: 1_000)
      op!(ops::Start, :logged_gates)
      (1..1_000).each { |id| StandardFlags.mode(:logged_gates, for: for_account(id)) }
      counts = StandardFlags::Exposures.counts(:logged_gates)
      expect(counts.keys).to contain_exactly("off", "sensor", "on")
      srm = StandardFlags::Exposures.srm(:logged_gates)
      expect([ srm[:status], srm[:periods].map { |period| period[:result].status } ]).to eq([ :untestable, [ :untestable ] ]) # was :mismatch
      expect(tool("experiment_srm", "key" => "logged_gates").dig("periods", 0, "status")).to eq("untestable")
    end

    it "tests each period of the epoch's weight history against its weights" do
      allow(StandardFlags::Exposures).to receive(:settle).and_return(0) # see "waits out the settle window"
      fixed_salt!
      start_split({ "control" => 5_000, "savings" => 5_000 })
      (1..400).each { |id| ask(id) }
      op!(ops::SetWeights, :home_hero, weights: { "control" => 2_000, "savings" => 8_000 })
      (401..800).each { |id| ask(id) }
      srm = StandardFlags::Exposures.srm(:home_hero)
      expect(srm.slice(:key, :epoch, :status)).to eq(key: :home_hero, epoch: 1, status: :ok)
      expect(srm[:periods].map { |period| [ period[:weights], period[:counts].values.sum, period[:result].status ] })
        .to eq([ [ { "control" => 5_000, "savings" => 5_000 }, 400, :ok ], [ { "control" => 2_000, "savings" => 8_000 }, 400, :ok ] ])
      expect(srm[:periods].first[:until]).to eq(srm[:periods].last[:since])
    end

    it "alarms on a skewed sample and waits on a thin one" do
      start_split({ "control" => 5_000, "savings" => 5_000 })
      rule = store.rule(:home_hero)
      200.times { |i| store.put_exposure(:home_hero, unit: :account, unit_key: "c#{i}", value: "control") }
      expect(StandardFlags::Exposures.srm(:home_hero)[:status]).to eq(:mismatch)
      expect(StandardFlags::Exposures.srm(:home_hero, minimum: 1_000)[:status]).to eq(:thin)
      expect(rule.exposure_epoch).to eq(1)
    end

    it "doesn't test weights that predate the weight history, and has nothing to test without weights" do
      store.put_rule(:home_hero, status: :running, variant_weights: { "control" => 5_000, "savings" => 5_000 })
      200.times { |i| store.put_exposure(:home_hero, unit: :account, unit_key: "c#{i}", value: "control") }
      srm = StandardFlags::Exposures.srm(:home_hero)
      expect(srm[:periods].map { |period| period.slice(:since, :until, :known) }).to eq([ { since: nil, until: nil, known: false } ])
      expect(srm[:status]).to eq(:unknown_weights)
      store.put_rule(:home_hero, variant_weights: {})
      StandardFlags::Runtime.expire! # readouts read rules through the process cache
      expect(StandardFlags::Exposures.srm(:home_hero)).to include(periods: [], status: nil)
    end

    it "keeps the weights that predate the history as an untested first period when they change" do
      store.put_rule(:home_hero, status: :running, variant_weights: { "control" => 5_000, "savings" => 5_000 })
      150.times { |i| store.put_exposure(:home_hero, unit: :account, unit_key: "a#{i}", value: "control", exposed_at: Time.now.utc - 60) }
      150.times { |i| store.put_exposure(:home_hero, unit: :account, unit_key: "b#{i}", value: "savings", exposed_at: Time.now.utc - 60) }
      op!(ops::SetWeights, :home_hero, weights: { "control" => 2_000, "savings" => 8_000 })
      expect(history.first).to include("epoch" => 1, "since" => nil, "weights" => { "control" => 5_000, "savings" => 5_000 })
      periods = StandardFlags::Exposures.srm(:home_hero)[:periods]
      expect(periods.map { |period| [ period[:known], period[:counts].values.sum, period[:result].status ] })
        .to eq([ [ false, 300, :unknown_weights ], [ true, 0, :thin ] ])
    end

    it "doesn't test against weights a store without the history can't vouch for" do
      start_split({ "control" => 5_000, "savings" => 5_000 })
      allow(store).to receive(:experiment_columns?).and_return(false)
      200.times { |i| store.put_exposure(:home_hero, unit: :account, unit_key: "c#{i}", value: "control") }
      expect(StandardFlags::Exposures.srm(:home_hero)).to include(status: :unknown_weights, history: false)
    end

    it "doesn't count what old rules served after a weight change against the new weights" do
      start_split({ "control" => 5_000, "savings" => 5_000 })
      (1..10).each { |id| ask(id) }
      allow(StandardFlags::Runtime).to receive(:expire!) # another process, still holding the old rules
      op!(ops::SetWeights, :home_hero, weights: { "control" => 0, "savings" => 10_000 })
      served = (11..60).map { |id| ask(id) }
      expect(served.uniq.sort).to eq(%w[control savings]) # the old split served them
      first, last = StandardFlags::Exposures.srm(:home_hero)[:periods]
      expect([ first[:counts].values.sum, last[:counts] ]).to eq([ 10, {} ])
      expect(last[:result].status).not_to eq(:mismatch)
    end

    it "waits out the settle window after a weight change, then counts units by their first exposure" do
      start_split({ "control" => 5_000, "savings" => 5_000 })
      op!(ops::SetWeights, :home_hero, weights: { "control" => 0, "savings" => 10_000 })
      changed = Time.iso8601(history.last["since"])
      settle = StandardFlags::Exposures.settle
      expect(settle).to eq(StandardFlags.config.refresh_interval + 60)
      store.put_exposure(:home_hero, unit: :account, unit_key: "stale", value: "control", exposed_at: changed + settle - 1)
      150.times { |i| store.put_exposure(:home_hero, unit: :account, unit_key: "s#{i}", value: "savings", exposed_at: changed + settle) }
      period = StandardFlags::Exposures.srm(:home_hero)[:periods].last
      expect(period).to include(counted_since: changed + settle, counts: { "savings" => 150 })
      expect(period[:result].status).to eq(:ok)
    end

    it "doesn't test a sticky: false flag's periods once its weights change, since returning units move between them" do
      define_flags do
        instance_eval(&OperationHelpers::REGISTRY)
        experiment :loose_copy, owner: "growth", variants: %w[control long], unit: :account, sticky: false,
                                bucketing: { version: 2, salt: "srm-spec-loose-copy" } # see fixed_salt!
      end
      op!(ops::SetVariants, :loose_copy, weights: { "control" => 5_000, "long" => 5_000 })
      op!(ops::Start, :loose_copy)
      (1..600).each { |id| StandardFlags.variant(:loose_copy, for: for_account(id)) }
      expect(StandardFlags::Exposures.srm(:loose_copy)[:status]).to eq(:ok)
      op!(ops::SetWeights, :loose_copy, weights: { "control" => 1_000, "long" => 9_000 })
      (1..800).each { |id| StandardFlags.variant(:loose_copy, for: for_account(id)) }
      srm = StandardFlags::Exposures.srm(:loose_copy)
      expect([ srm[:status], srm[:periods].map { |period| period[:result].status } ]).to eq([ :untestable, %i[untestable untestable] ])
    end
  end

  describe "config.count_filter" do
    it "shows counts as they are without a filter" do
      expect(StandardFlags::Exposures.filter(:home_hero, { "control" => 2 })).to eq(counts: { "control" => 2 }, suppressed: false)
    end

    it "suppresses what the filter suppresses or changes" do
      StandardFlags.config.count_filter = ->(counts, key:) { counts.transform_values { |n| n < 3 ? nil : n }.merge(key => 0) }
      expect(StandardFlags::Exposures.filter(:home_hero, { "control" => 2, "savings" => 9 }))
        .to eq(counts: { "control" => nil, "savings" => 9 }, suppressed: true)
      StandardFlags.config.count_filter = ->(counts, **) { counts }
      expect(StandardFlags::Exposures.filter(:home_hero, { "control" => 12 })[:suppressed]).to be(false)
      StandardFlags.config.count_filter = ->(counts, **) { counts.transform_values { |n| (n / 10) * 10 } }
      expect(StandardFlags::Exposures.filter(:home_hero, { "control" => 12 })).to eq(counts: { "control" => 10 }, suppressed: true)
    end

    it "suppresses everything when the filter raises or returns something else, reported once each" do
      reported = []
      StandardFlags.config.error_reporter = ->(error, _context) { reported << error.message }
      StandardFlags.config.count_filter = ->(*) { raise IOError }
      expect(StandardFlags::Exposures.filter(:home_hero, { "control" => 12 })).to eq(counts: { "control" => nil }, suppressed: true)
      StandardFlags.config.count_filter = ->(*) { [] }
      expect(StandardFlags::Exposures.filter(:home_hero, { "control" => 12 })[:suppressed]).to be(true)
      expect(reported).to eq([ "count_filter failed: IOError", "count_filter failed: TypeError" ])
      expect { StandardFlags.config.count_filter = 3 }.to raise_error(ArgumentError, /count_filter/)
    end

    def expose(count, value, prefix, at: Time.now.utc)
      count.times { |i| store.put_exposure(:home_hero, unit: :account, unit_key: "#{prefix}#{i}", value: value, exposed_at: at) }
    end

    it "never lets a suppressed cell be worked out by subtracting one printed count from another" do
      start_split({ "control" => 5_000, "savings" => 5_000 })
      expose(100, "control", "a")
      expose(100, "savings", "b")
      op!(ops::SetWeights, :home_hero, weights: { "control" => 1_000, "savings" => 9_000 })
      later = Time.now.utc + StandardFlags::Exposures.settle + 5
      expose(1, "control", "c", at: later) # the small cell
      expose(150, "savings", "d", at: later)
      StandardFlags.config.count_filter = ->(counts, **) { counts.transform_values { |n| n < 3 ? nil : n } }
      status = tool("experiment_status", "key" => "home_hero")
      srm = tool("experiment_srm", "key" => "home_hero")
      shown = [ status["counts"], *srm["periods"].map { |period| period["counts"] } ]
      expect(shown.map { |counts| counts["control"] }).to eq([ nil, nil, nil ])
      expect(shown.map { |counts| counts["savings"] }).to eq([ 250, 100, 150 ])
      expect([ status["suppressed"], status["srm"]["p"], *srm["periods"].map { |period| period["suppressed"] } ]).to eq([ true, nil, true, true ])
      expect(srm["periods"].flat_map(&:keys) & %w[total chi2 p expected]).to eq([])
    end

    it "hides a value whose exposures outside every period would show as a difference" do
      start_split({ "control" => 5_000, "savings" => 5_000 })
      store.put_exposure(:home_hero, unit: :account, unit_key: "early", value: "control", exposed_at: Time.now.utc - 60)
      100.times { |i| store.put_exposure(:home_hero, unit: :account, unit_key: "a#{i}", value: "control") }
      100.times { |i| store.put_exposure(:home_hero, unit: :account, unit_key: "b#{i}", value: "savings") }
      StandardFlags.config.count_filter = ->(counts, **) { counts.transform_values { |n| n < 3 ? nil : n } }
      status = tool("experiment_status", "key" => "home_hero")
      srm = tool("experiment_srm", "key" => "home_hero")
      expect([ status["counts"]["control"], srm["periods"].first["counts"]["control"] ]).to eq([ nil, nil ])
      expect(status["counts"]["savings"]).to eq(100)
    end

    it "shows a suppressed period's status as suppressed when it follows from the counts alone" do
      start_split({ "control" => 5_000, "savings" => 5_000 })
      2.times { |i| store.put_exposure(:home_hero, unit: :account, unit_key: "a#{i}", value: "control") }
      StandardFlags.config.count_filter = ->(counts, **) { counts.transform_values { |n| n < 3 ? nil : n } }
      expect(tool("experiment_srm", "key" => "home_hero")["periods"].first).to include("status" => "suppressed")
      expect(tool("experiment_status", "key" => "home_hero")["srm"]).to include("status" => "suppressed")
    end

    it "filters flags:exposures:reconcile output" do
      StandardFlags.config.count_filter = ->(counts, **) { counts.transform_values { |n| n < 3 ? nil : n } }
      text = StandardFlags::Exposures.render_reconciled([ [ :home_hero, { "1" => { "control" => 9 } }, { "1" => { "control" => 9, "savings" => 1 } } ] ])
      expect(text).to eq(%(home_hero: {"1":{"control":9}} -> {"1":{"control":9,"savings":null}}))
    end
  end

  describe "MCP tools" do
    before do
      fixed_salt!
      start_split({ "control" => 5_000, "savings" => 5_000 })
      op!(ops::SetDescription, :home_hero, description: "Hero copy")
      (1..300).each { |id| ask(id) }
      store.put_exposure(:home_hero, unit: :account, unit_key: "x1", value: "savings")
    end

    it "experiment_status shows the rule, epoch, weights, history, counts and SRM" do
      status = tool("experiment_status", "key" => "home_hero")
      counts = StandardFlags::Exposures.counts(:home_hero)
      expect(status).to include("key" => "home_hero", "kind" => "experiment", "sticky" => true, "epoch" => 1,
                                "description" => "Hero copy", "weights" => { "control" => 5_000, "savings" => 5_000 },
                                "counts" => counts, "suppressed" => false, "total" => 301)
      expect(status["rule"]).to include("exposure_epoch" => 1, "description" => "Hero copy")
      expect(status["weight_history"].size).to eq(1)
      expect(status["srm"]).to include("status" => "ok", "periods" => 1, "minimum" => 100, "p" => a_kind_of(Float))
    end

    it "never prints a count the filter suppressed, nor a total or statistic that would reveal it" do
      StandardFlags.config.count_filter = ->(counts, **) { counts.to_h { |value, n| [ value, value == "savings" ? nil : n ] } }
      status = tool("experiment_status", "key" => "home_hero")
      srm = tool("experiment_srm", "key" => "home_hero")
      period = srm["periods"].first
      expect(status).to include("suppressed" => true, "counts" => include("savings" => nil), "srm" => include("p" => nil))
      expect(status).not_to have_key("total")
      expect(period).to include("suppressed" => true, "status" => "ok", "df" => 1)
      expect(period.keys).not_to include("total", "chi2", "p", "expected")
      savings = StandardFlags::Exposures.counts(:home_hero)["savings"]
      expect(JSON.generate([ status, srm ])).not_to match(/\b#{savings}\b/)
    end

    it "experiment_srm shows each period's statistics when nothing is suppressed" do
      srm = tool("experiment_srm", "key" => "home_hero")
      expect(srm).to include("key" => "home_hero", "epoch" => 1, "status" => "ok", "alarm_p" => 0.001, "minimum" => 100)
      expect(srm["periods"].first).to include("total" => 301, "df" => 1, "suppressed" => false)
      expect(srm["periods"].first.keys).to include("chi2", "p", "expected", "since", "until", "weights")
      expect(tool("experiment_srm", "key" => "home_hero", "epoch" => 4)["periods"].first).to include("status" => "unknown_weights", "df" => nil)
    end

    it "refuse flags that record no exposures, readers the policy denies, and a store without the ledger" do
      expect(tool("experiment_status", "key" => "new_checkout").dig("error", "code")).to eq("invalid_arguments")
      expect(tool("experiment_srm", "key" => "nope").dig("error", "code")).to eq("unknown_flag")
      allow(store).to receive(:exposures?).and_return(false)
      expect(tool("experiment_status", "key" => "home_hero").dig("error", "code")).to eq("store_error")
    end

    it "turn store failures and a rule that vanished into tool errors" do
      allow(store).to receive(:count_exposures).and_raise(StandardFlags::Runtime::StoreError.new("x", cause_class: "PG::ConnectionBad"))
      expect(tool("experiment_status", "key" => "home_hero")["error"]).to eq("code" => "store_error", "message" => "could not read the store (PG::ConnectionBad)")
      allow(store).to receive(:load).and_return(StandardFlags::Runtime::Loaded.new(rules: [], cohorts: []))
      expect(tool("experiment_srm", "key" => "home_hero")["error"]).to eq("code" => "invalid_arguments", "message" => "no stored rule for :home_hero")
    end

    it "experiment_status answers for a flag with no stored rule yet" do
      define_flags do
        instance_eval(&OperationHelpers::REGISTRY)
        experiment :fresh_copy, owner: "growth", variants: %w[control long], unit: :account
      end
      expect(tool("experiment_status", "key" => "fresh_copy")).to include("rule" => nil, "epoch" => nil, "counts" => {}, "srm" => nil)
    end

    it "set_weights and restart run their operations, with a reason" do
      result = tool("set_weights", "key" => "home_hero", "weights" => { "control" => 2_000, "savings" => 8_000 }, "reason" => "shift")
      expect(result).to include("epoch" => 1)
      expect(tool("restart", "key" => "home_hero", "reason" => "x").dig("error", "code")).to eq("invalid")
      op!(ops::Pause, :home_hero)
      expect(tool("restart", "key" => "home_hero", "fresh" => true, "reason" => "new run")).to include("fresh" => true, "epoch" => 2)
      expect(tool("set_weights", "key" => "home_hero", "weights" => {}).dig("error", "code")).to eq("invalid_arguments")
    end
  end
end
