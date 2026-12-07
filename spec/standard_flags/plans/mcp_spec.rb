require "spec_helper"

RSpec.describe StandardFlags::MCP::ListPlans, :plans, registry: PlanHelpers::REGISTRY do
  let(:store) { StandardFlags::Runtime::MemoryStore.new }
  let(:audit_rows) { [] }
  let(:operator) { OperationHelpers::User.new(5) }

  before do
    StandardFlags.config.runtime_rules = true
    StandardFlags.config.runtime_store = store
    StandardFlags.config.error_reporter = ->(*) { nil }
    install_audit_rows
    travel_to Time.utc(2026, 12, 1, 9)
  end

  after { StandardFlags::Operations::Audit.reset! }

  def call(name, arguments, actor: StandardFlags::Actor.system("agent"))
    StandardFlags::MCP.tool(name).call(arguments, actor: actor)
  end

  def start_careful
    call("start_plan", { "plan" => "careful", "target_key" => "new_checkout", "reason" => "ship" })
  end

  it "starts a plan on a flag" do
    started = start_careful
    expect(started).to include("plan" => "careful", "target" => "flag:new_checkout", "revision" => 0)
    expect(started["run"]).to include("id" => "1", "status" => "running", "stage_bps" => 100)
  end

  it "starts a plan on a record, at a stage" do
    PlanHelpers::ROLLOUTS["r1"] = PlanHelpers::Rollout.new("r1")
    result = call("start_plan", { "plan" => "canary", "target_type" => "rollout", "target_key" => "r1", "stage" => 1, "reason" => "go" })
    expect(result["run"]).to include("stage_bps" => 1_000, "target" => { "type" => "rollout", "key" => "r1" })
  end

  it "lists templates and runs" do
    start_careful
    listed = call("list_plans", {})
    expect(listed["plans"].map { |plan| plan["name"] }).to eq(%w[canary careful quick])
    expect(listed["plans"].find { |plan| plan["name"] == "careful" })
      .to include("stages" => [ 100, 1_000, 5_000, 10_000 ], "bake" => 3_600.0, "guards" => [ "error_rate" ],
                  "on_halt" => { "harm" => "pause", "thin" => "hold", "srm" => "hold" })
    expect(listed["runs"]).to contain_exactly(include("id" => "1", "status" => "running", "target" => { "type" => "flag", "key" => "new_checkout" }))
  end

  it "halts, resumes and advances a run, each audited" do
    start_careful
    halted = call("halt_plan", { "run_id" => "1", "reason" => "looks off", "action" => "hold", "expected_revision" => 0 })
    expect(halted).to include("action" => "hold", "cause" => "manual")
    expect(call("list_plans", { "status" => "halted" })["runs"].map { |run| run["halt_reason"] }).to eq([ "looks off" ])
    expect(call("resume_plan", { "run_id" => "1", "reason" => "fine" })["run"]).to include("status" => "running")
    expect(call("advance_plan", { "run_id" => "1", "reason" => "skip the wait" })["run"]).to include("stage_bps" => 1_000)
    expect(audit_rows.map(&:first).grep(/plan/)).to eq(%w[standard_flags.plan.started standard_flags.plan.halted
                                                        standard_flags.plan.resumed standard_flags.plan.advanced])
  end

  it "cancels a run" do
    start_careful
    expect(call("cancel_plan", { "run_id" => "1", "reason" => "not needed" })["run"]).to include("status" => "cancelled")
    expect(call("list_plans", { "status" => "cancelled" })["runs"].size).to eq(1)
  end

  it "applies limit after leaving out the plans the actor can't read (review L2)" do
    start_careful
    5.times do |i|
      PlanHelpers::ROLLOUTS["r#{i}"] = PlanHelpers::Rollout.new("r#{i}")
      call("start_plan", { "plan" => "canary", "target_type" => "rollout", "target_key" => "r#{i}", "reason" => "go" })
    end
    StandardFlags.config.authorize = ->(_actor, _scope, key) { key != "plan:canary" }
    expect(call("list_plans", { "limit" => 3 }, actor: operator)["runs"].map { |run| run["plan"] }).to eq(%w[careful])
  end

  it "answers empty lists without reading the store when no plan is declared (review L3)" do
    StandardFlags.define { instance_eval(&OperationHelpers::REGISTRY) }
    expect(StandardFlags::Plans).not_to receive(:store)
    expect(call("list_plans", {})).to eq("plans" => [], "runs" => [])
  end

  it "returns operation failures as tool errors" do
    expect(call("halt_plan", { "run_id" => "9", "reason" => "x" })).to eq("error" => { "code" => "unknown_run", "message" => "no plan run \"9\"" })
    expect(call("start_plan", { "plan" => "careful", "target_key" => "new_checkout", "reason" => "x" }, actor: operator).dig("error", "code"))
      .to eq("unauthorized")
    expect(call("list_plans", { "status" => "lost" }).dig("error", "code")).to eq("invalid_arguments")
  end

  it "lists only the plans the actor may read" do
    start_careful
    StandardFlags.config.authorize = ->(_actor, _scope, key) { key == "plan:quick" }
    expect(call("list_plans", {}, actor: operator)).to eq("plans" => [ StandardFlags::MCP.json(StandardFlags.registry.plan(:quick).summary) ],
                                                           "runs" => [])
    StandardFlags.config.authorize = ->(*) { false }
    expect(call("list_plans", {}, actor: operator).dig("error", "code")).to eq("unauthorized")
  end

  it "says so when the runs can't be read" do
    allow(StandardFlags::Plans.store).to receive(:runs).and_raise(StandardFlags::Runtime::StoreError.new("x", cause_class: "PG::ConnectionBad"))
    expect(call("list_plans", {})).to eq("error" => { "code" => "store_error", "message" => "could not read plan runs (PG::ConnectionBad)" })
  end
end
