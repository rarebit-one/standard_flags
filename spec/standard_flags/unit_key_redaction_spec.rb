require "spec_helper"
require "pp"

# Unit keys (phone numbers, emails) must never reach a console through
# inspect, to_s or pp, from any value object or memo that holds one.
RSpec.describe "unit key redaction", registry: RuntimeHelpers::REGISTRY do
  let(:secret) { "+15550100001" }

  def printed(object)
    "#{object.inspect} #{object} #{PP.pp(object, +'')} #{PP.pp([ object, { x: object } ], +'')}"
  end

  it "keeps the key out of every exposure value object" do
    candidate = StandardFlags::Runtime::Candidate.new(rule_id: 1, key: :home_hero, epoch: 1, unit: :account, unit_key: secret,
                                                       value: "on", sticky: true, existing: false)
    evaluation = StandardFlags::Evaluation.new(key: :home_hero, value: "on", variant: "on", reason: "SPLIT", error_code: nil,
                                               rule_id: "variants", source_env_var: nil)
    resolution = StandardFlags::Evaluator::Resolution.new(evaluation: evaluation, candidate: candidate, ledger: [ 1, secret ])
    trail = StandardFlags::Resolvers::Trail.new(candidate, [ 1, secret ])
    exposure = StandardFlags::Runtime::Exposure.new(rule_id: 1, epoch: 1, unit: "account", unit_key: secret, value: "on")
    membership = StandardFlags::Runtime::Membership.new(rule_id: 1, cohort_id: nil, unit: :account, unit_key: secret, value: "on",
                                                       expires_at: nil)
    batch = StandardFlags::Exposures::Batch.new(StandardFlags.registry, StandardFlags.registry[:home_hero],
                                                [ [ resolution, [ :home_hero, [], secret ] ] ], [])
    [ candidate, resolution, trail, exposure, membership, batch ].each do |object|
      expect(printed(object)).not_to include(secret), "#{object.class} leaks the unit key"
    end
  end

  it "keeps the key out of an OFREP request and a restore plan" do
    request = StandardFlags::OFREP::Request.new(client: StandardFlags::Client.empty, targeting_key: secret)
    plan = StandardFlags::Operations::Restore::Plan.new(changes: [ "members +1 (account)" ], attributes: { status: "running" },
                                                        remove: [ { unit: :account, keys: [ secret ] } ],
                                                        add: [ { unit: :account, keys: [ secret, "+15550100002" ], value: "on", expires_at: nil } ])
    [ request, plan ].each do |object|
      expect(printed(object)).not_to include(secret), "#{object.class} leaks the unit key"
    end
    expect(request.inspect).to include("targeting_key=[FILTERED]")
    expect(request.with(targeting_key: nil).inspect).to include("targeting_key=nil")
    expect(plan.inspect).to include("remove=1 key(s) add=2 key(s)", "members +1 (account)")
    expect(request.targeting_key).to eq(secret) # still there to read
  end

  it "keeps the key out of the unit of work's memo" do
    with_rule(:home_hero, variants: { "control" => 3_400, "savings" => 3_300, "privacy" => 3_300 })
    Rails.application.executor.wrap do
      StandardFlags.variant(:home_hero, for: StandardFlags::Context.new(actors: { account: secret }))
      memo = ActiveSupport::IsolatedExecutionState[StandardFlags::Memo::KEY]
      expect(memo).not_to be_empty
      expect(printed(memo)).not_to include(secret)
    end
  end
end
