require "spec_helper"

# `config.runtime_store` takes any Runtime::Store. An app with its own store
# and no plans must work as it did before plans: no plan store is touched,
# and ActiveRecord is never asked for (review C1).
RSpec.describe StandardFlags::Plans, ".store", registry: proc {
  unit :account, from: ->(ctx) { ctx.account }
  flag :tracked, owner: "payments", remove_by: "2099-01-01", final: true, unit: :account, log_exposure: true
} do
  # Every call forwarded to a MemoryStore, but not one.
  let(:inner) { StandardFlags::Runtime::MemoryStore.new }
  let(:store) do
    Class.new(StandardFlags::Runtime::Store) do
      def initialize(inner) = (@inner = inner)
      def respond_to_missing?(name, all = false) = @inner.respond_to?(name, all) || super
      def method_missing(name, ...) = @inner.respond_to?(name) ? @inner.public_send(name, ...) : super
      %i[revision load memberships ready? write exposures? experiment_columns? purge_exposures].each do |name|
        define_method(name) { |*args, **options, &block| @inner.public_send(name, *args, **options, &block) }
      end
    end.new(inner)
  end

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    StandardFlags.config.error_reporter = ->(*) { nil }
    allow(StandardFlags::Plans::ActiveRecordStore).to receive(:new).and_call_original
  end

  context "with no plan declared" do
    it "restarts a paused log_exposure flag without touching a plan store" do
      op!(StandardFlags::Operations::Ramp, :tracked, bps: 500)
      op!(StandardFlags::Operations::Start, :tracked)
      op!(StandardFlags::Operations::Pause, :tracked)
      expect(op!(StandardFlags::Operations::Restart, :tracked).value).to include(fresh: false)
      expect(StandardFlags::Plans::ActiveRecordStore).not_to have_received(:new)
    end

    it "purges a stopped flag's exposures without touching a plan store" do
      op!(StandardFlags::Operations::Ramp, :tracked, bps: 500)
      op!(StandardFlags::Operations::Start, :tracked)
      op!(StandardFlags::Operations::Stop, :tracked, serve: true)
      inner.put_exposure(:tracked, unit: :account, unit_key: "1", value: true, exposed_at: Time.now.utc - (2 * 86_400))
      StandardFlags.config.exposure_retention = 86_400
      expect(StandardFlags::Runtime.purge_exposures!).to eq(tracked: 1)
      expect(StandardFlags::Plans::ActiveRecordStore).not_to have_received(:new)
    end
  end

  context "with a plan declared and no config.plan_store", registry: proc {
    unit :account, from: ->(ctx) { ctx.account }
    flag :tracked, owner: "payments", remove_by: "2099-01-01", final: true, unit: :account, log_exposure: true
    plan :quick, stages: [ 500, 10_000 ], bake: 600
  } do
    it "keeps runs in a MemoryStore for that runtime store, not the ActiveRecord store" do
      expect(described_class.store).to be_a(StandardFlags::Plans::MemoryStore).and equal(described_class.store)
      op!(StandardFlags::Operations::StartPlan, :quick, target: :tracked)
      expect(described_class.active_flag_keys).to eq(Set[:tracked])
      expect(StandardFlags::Plans::ActiveRecordStore).not_to have_received(:new)
    end
  end
end
