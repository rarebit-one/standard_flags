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
end
