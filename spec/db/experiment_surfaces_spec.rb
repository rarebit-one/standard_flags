require "spec_helper"

RSpec.describe "experiment surfaces on Postgres", :db, registry: OperationHelpers::REGISTRY do
  let(:models) { StandardFlags::Runtime::Models }
  let(:ops) { StandardFlags::Operations }

  before do
    require "standard_flags/runtime/active_record_store"
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.track_evaluations = false
  end

  after { models::Rule.reset_column_information }

  def ask(id)
    StandardFlags.variant(:home_hero, for: for_account(id))
  end

  # Seeds the rule with a fixed salt, so the sample ratio check below hashes
  # the same units every run (a random salt fails it about 0.1% of runs).
  def fixed_salt!
    models::Rule.create!(key: "home_hero", salt: "home-hero-fixed", hash_version: 2, status: "draft")
  end

  def start_split
    op!(ops::SetVariants, :home_hero, weights: { "control" => 5_000, "savings" => 5_000 })
    op!(ops::Start, :home_hero)
  end

  it "stores the description and weight history, and restarts fresh into a new epoch" do
    start_split
    op!(ops::SetDescription, :home_hero, description: "Hero copy")
    (1..40).each { |id| ask(id) }
    op!(ops::SetWeights, :home_hero, weights: { "control" => 2_000, "savings" => 8_000 })
    op!(ops::Pause, :home_hero)
    op!(ops::Restart, :home_hero, fresh: true)
    row = models::Rule.find_by(key: "home_hero")
    expect([ row.description, row.exposure_epoch, row.weight_history.map { |entry| entry["epoch"] } ]).to eq([ "Hero copy", 2, [ 1, 1, 2 ] ])
    expect(StandardFlags::Exposures.counts(:home_hero, epoch: 1).values.sum).to eq(40)
    expect(StandardFlags::Exposures.counts(:home_hero)).to eq({})
  end

  it "reads exposures as a relation an app can join to its funnel" do
    start_split
    (1..30).each { |id| ask(id) }
    relation = StandardFlags::Exposures.for(:home_hero)
    expect(relation).to be_a(ActiveRecord::Relation)
    expect(relation.where(value: "control").count + relation.where(value: "savings").count).to eq(30)
  end

  it "counts exposures in a window and checks the sample ratio" do
    fixed_salt!
    start_split
    (1..300).each { |id| ask(id) }
    expect(StandardFlags::Exposures.counts(:home_hero, since: Time.now.utc + 60)).to eq({})
    expect(StandardFlags::Exposures.counts(:home_hero, before: Time.now.utc + 60).values.sum).to eq(300)
    srm = StandardFlags::Exposures.srm(:home_hero)
    expect([ srm[:status], srm[:periods].first[:counts].values.sum ]).to eq([ :ok, 300 ])
    expect(StandardFlags::Exposures.exposed_values(unit: :account, unit_key: "1")).to eq(home_hero: ask(1))
  end

  it "answers that there are no experiment columns when the schema can't be read" do
    allow(models::Rule).to receive(:column_names).and_raise(ActiveRecord::ConnectionNotEstablished)
    expect(StandardFlags::Runtime::ActiveRecordStore.new.experiment_columns?).to be(false)
  end

  it "works without the experiment columns, except for descriptions" do
    models::Record.transaction do
      connection = models::Record.connection
      connection.remove_column(:standard_flags_rules, :description)
      connection.remove_column(:standard_flags_rules, :weight_history)
      models::Rule.reset_column_information
      StandardFlags.config.runtime_store = StandardFlags::Runtime::ActiveRecordStore.new
      start_split
      op!(ops::SetWeights, :home_hero, weights: { "control" => 3_000, "savings" => 7_000 })
      expect(op(ops::SetDescription, :home_hero, description: "x").errors.first).to include("run bin/rails g standard_flags:migrations")
      rule = StandardFlags::Runtime.store.load.rules.first
      expect([ rule.weight_history, rule.description, rule.weights ]).to eq([ [], nil, { "control" => 3_000, "savings" => 7_000 } ])
      expect(StandardFlags::Exposures.srm(:home_hero)[:periods].size).to eq(1)
      raise ActiveRecord::Rollback
    end
  end

  def drop_experiment_columns
    connection = models::Record.connection
    connection.remove_column(:standard_flags_rules, :description)
    connection.remove_column(:standard_flags_rules, :weight_history)
    models::Rule.reset_column_information
    StandardFlags.config.runtime_store = StandardFlags::Runtime::ActiveRecordStore.new
  end

  it "doesn't test a split whose weights changed against the latest weights when the store keeps no history" do
    models::Record.transaction do
      drop_experiment_columns
      start_split
      (1..400).each { |id| ask(id) }
      op!(ops::SetWeights, :home_hero, weights: { "control" => 1_000, "savings" => 9_000 })
      StandardFlags::Runtime.expire! # the outer transaction never commits, so expire by hand
      (401..800).each { |id| ask(id) }
      expect(StandardFlags::Exposures.srm(:home_hero)).to include(status: :unknown_weights, history: false)
      srm = StandardFlags::MCP.tool("experiment_srm").call({ "key" => "home_hero" }, actor: system_actor)
      expect(srm).to include("status" => "unknown_weights", "note" => a_string_including("standard_flags:migrations"))
      raise ActiveRecord::Rollback
    end
  end

  it "refuses a fresh restart on a store without the exposures migration" do
    models::Record.transaction do
      models::Record.connection.remove_column(:standard_flags_rules, :exposure_epoch)
      models::Rule.reset_column_information
      StandardFlags.config.runtime_store = StandardFlags::Runtime::ActiveRecordStore.new
      start_split
      op!(ops::Pause, :home_hero)
      expect(op(ops::Restart, :home_hero, fresh: true).errors.first).to include("exposure")
      raise ActiveRecord::Rollback
    end
  end

  it "keeps the weight history out of the rules every process loads" do
    StandardFlags.config.runtime_store = StandardFlags::Runtime::ActiveRecordStore.new
    start_split
    op!(ops::SetWeights, :home_hero, weights: { "control" => 2_000, "savings" => 8_000 })
    expect(StandardFlags::Runtime.store.load.rules.first.weight_history).to eq([])
    expect(StandardFlags::Exposures.srm(:home_hero)[:periods].size).to eq(2)
  end

  it "keeps a unit's first exposure when a later claim changes its value" do
    store = StandardFlags::Runtime::ActiveRecordStore.new
    StandardFlags.config.runtime_store = store
    start_split
    rule_id = models::Rule.first.id
    store.claim_exposures(rule_id: rule_id, epoch: 1, unit: :account, entries: [ [ "u1", "control" ] ], replace: true)
    first = models::Exposure.pick(:first_exposed_at)
    sleep 0.01
    store.claim_exposures(rule_id: rule_id, epoch: 1, unit: :account, entries: [ [ "u1", "savings" ] ], replace: true)
    expect(models::Exposure.pick(:value, :first_exposed_at)).to eq([ "savings", first ])
    expect(models::Exposure.pick(:exposed_at)).to be > first
    expect(store.first_seen_counts(rule_id: rule_id, epoch: 1, since: first)).to eq("savings" => 1)
    expect(store.first_seen_counts(rule_id: rule_id, epoch: 1, since: first + 1)).to eq({})
    expect(store.first_seen_counts(rule_id: rule_id, epoch: 1, since: nil, before: first)).to eq({})
  end

  # Asks for each list of ids on its own connection, in a unit of work that
  # pinned the rules before the block's change: one waits until the change
  # has committed (a long job), one asks while it commits, so its claims
  # queue on the rule row and land after it. Returns the values served.
  def served_by_old_rules(long_job, in_flight)
    pinned = Queue.new
    go = Queue.new
    workers = [ long_job, in_flight ].map do |ids|
      Thread.new do
        models::Record.connection_pool.with_connection do
          StandardFlags::Memo.open do
            ask(ids.first) # pins this unit of work's rules
            pinned << true
            go.pop
            ids.drop(1).map { |id| ask(id) }
          end
        end
      end
    end
    2.times { pinned.pop }
    waiting = "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock'"
    models::Record.transaction do
      yield
      go << true
      Timeout.timeout(5) { sleep 0.01 until models::Record.connection.select_value(waiting).to_i.positive? }
    end
    go << true
    workers.flat_map(&:value).tally
  end

  # Other processes keep serving the old split for a while after a weight
  # change: a unit of work pins the rules it started with, a cache refreshes
  # every few seconds, and a claim waiting on the rule row commits after the
  # change. None of what they write counts against the new weights.
  it "doesn't count claims other connections served from old rules against the new weights" do
    StandardFlags.config.runtime_store = StandardFlags::Runtime::ActiveRecordStore.new
    start_split
    (1..10).each { |id| ask(id) }
    served = served_by_old_rules((11..60).to_a, (61..70).to_a) do
      op!(ops::SetWeights, :home_hero, weights: { "control" => 0, "savings" => 10_000 })
    end
    expect(served.keys.sort).to eq(%w[control savings])
    changed = Time.iso8601(models::Rule.first.weight_history.last["since"])
    expect(models::Exposure.where(value: "control").where(first_exposed_at: changed..).count).to be_positive # served before, written after
    (71..90).each { |id| ask(id) }
    # Those last units arrive once the change has settled.
    models::Exposure.where(unit_key: (71..90).map(&:to_s)).update_all([ "first_exposed_at = ?", changed + StandardFlags::Exposures.settle ])
    first, last = StandardFlags::Exposures.srm(:home_hero)[:periods]
    expect([ first[:counts].values.sum, last[:counts], last[:result].status ]).to eq([ 12, { "savings" => 20 }, :ok ]) # was :mismatch
  end
end
