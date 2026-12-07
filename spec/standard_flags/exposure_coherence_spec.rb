require "spec_helper"

# Interleaves asks, peeks and payloads across three contexts of one unit
# (one per client platform), on a sticky experiment and a non-sticky
# `log_exposure:` flag whose platform default differs per platform, with
# another writer sometimes claiming the experiment first. After every step,
# what this unit of work serves must agree with the ledger, and the counts
# with the rows.
RSpec.describe "exposure memo coherence", registry: proc {
  unit :account, from: ->(ctx) { ctx.account }
  experiment :home_hero, owner: "growth", variants: %w[control savings privacy], unit: :account, expose: [ :web ]
  flag :split_checkout, owner: "payments", remove_by: "2027-01-01", final: true, unit: :account, log_exposure: true,
                        expose: [ :web ], platform_default: { ios: true, web: true }
} do
  let(:store) { StandardFlags::Testing.runtime_store }
  let(:contexts) { %w[ios android web].map { |platform| for_account(7, client: { platform: platform }) } }
  let(:variants) { %w[control savings privacy] }
  let(:fail_variant) { { home_hero: "control", split_checkout: "off" } }

  before do
    with_rule(:home_hero, variants: { "control" => 3_400, "savings" => 3_300, "privacy" => 3_300 })
    with_rule(:split_checkout, percentage: 0)
  end

  def row(key)
    rows = store.exposure_rows(key)
    expect(rows.size).to be <= 1
    rows.first&.value
  end

  def counts_match_rows(key)
    counted = store.exposure_counts([ key ]).fetch(key, {}).fetch("1", {}).reject { |_, n| n.zero? }
    expect(counted).to eq(store.exposure_rows(key).map(&:value).tally)
  end


  # Wraps the store's claims: an armed competitor records a variant this
  # process wouldn't serve just before a sticky claim runs (so the claim
  # loses); an armed failure makes the next claim raise. Records which flag
  # each fired for.
  def wrap_claims(state, random)
    allow(store).to receive(:claim_exposures).and_wrap_original do |original, **args|
      key = %i[home_hero split_checkout].find { |each| store.rule(each).id == args[:rule_id] }
      if state[:fail_armed]
        state[:fail_armed] = false
        state[:failed] << key
        raise StandardFlags::Runtime::StoreError, "exposure write failed: IOError"
      end
      if state[:compete_armed] && key == :home_hero
        state[:compete_armed] = false
        state[:competed] = true
        hashed = StandardFlags.peek(:home_hero, for: contexts.first).variant
        store.put_exposure(:home_hero, unit: :account, unit_key: "7", value: (variants - [ hashed ]).sample(random: random))
      end
      original.call(**args)
    end
  end

  def run_steps(seed, steps: 40)
    random = Random.new(seed)
    state = { compete_armed: false, fail_armed: false, competed: false, failed: [] }
    wrap_claims(state, random)

    Rails.application.executor.wrap do
      steps.times do |step|
        context = contexts.sample(random: random)
        key = %i[home_hero split_checkout].sample(random: random)
        before = row(key)
        state[:competed] = false
        state[:failed_before] = state[:failed].dup
        trail = "seed #{seed}, step #{step}: #{key} on #{context.client.platform}"
        case random.rand(7)
        when 0, 1
          evaluation = StandardFlags.evaluate(key, for: context)
          check_ask(trail, key, before, evaluation, state)
        when 2
          StandardFlags.peek(key, for: context)
          expect(row(key)).to eq(before), "#{trail}: a peek changed the ledger"
        when 3
          StandardFlags.payload(:web, for: context)
          expect(row(key)).to eq(before), "#{trail}: a payload changed the ledger"
        when 4
          batch = Array.new(random.rand(2..4)) { contexts.sample(random: random) }
          found = StandardFlags.evaluations(key, for: batch.each_with_index.map { |each, i| StandardFlags::Context.new(actors: each.actors, client: each.client.to_h.merge(build: i.to_s)) })
          check_batch(trail, key, before, found.values, state)
        when 5
          state[:compete_armed] = true
        else
          state[:fail_armed] = true if step > 25 # late, so most of the run exercises the ledger
        end

        counts_match_rows(:home_hero)
        counts_match_rows(:split_checkout)
        check_every_context(trail, state)
      end
    end
    steps
  end

  def check_ask(trail, key, before, evaluation, state)
    if state[:failed].include?(key)
      expect([ evaluation.variant, evaluation.reason, evaluation.exposure ]).to eq([ fail_variant[key], "ERROR", nil ]), trail
      expect(row(key)).to eq(before), "#{trail}: a failed flag wrote the ledger"
      return
    end

    expect(row(key)).to eq(evaluation.variant), "#{trail}: asked #{evaluation.variant}, ledger #{row(key).inspect}"
    # An adopted winner stood before this ask's claim ran.
    expected = before == evaluation.variant || state[:competed] ? :existing : :fresh
    expect(evaluation.exposure).to eq(expected), "#{trail}: exposure #{evaluation.exposure.inspect}, ledger was #{before.inspect}"
  end

  # Items in order, as consecutive single reads: each reports :fresh
  # exactly when it moved the row (an adopted winner stood before), and the
  # row ends at the last value. From the first item whose claim failed (or
  # every item, if the flag failed earlier), each serves the fail value and
  # nothing more is written.
  def check_batch(trail, key, before, evaluations, state)
    failed_at = evaluations.index { |e| e.reason == "ERROR" }
    expect(failed_at).to eq(0), "#{trail}: a flag that failed earlier served #{evaluations.first.variant}" if state[:failed_before].include?(key)
    if failed_at
      expect(evaluations[failed_at..].map { |e| [ e.variant, e.exposure ] }.uniq).to eq([ [ fail_variant[key], nil ] ]), trail
      expect(state[:failed]).to include(key)
    end

    current = before
    evaluations[0...(failed_at || evaluations.size)].each_with_index do |evaluation, i|
      expected = current == evaluation.variant || (key == :home_hero && state[:competed]) ? :existing : :fresh
      expect(evaluation.exposure).to eq(expected), "#{trail}: batch item #{i} #{evaluation.variant} #{evaluation.exposure.inspect}, row was #{current.inspect}"
      current = evaluation.variant
    end
    expect(row(key)).to eq(current), "#{trail}: batch served #{evaluations.map(&:variant).inspect}, ledger #{row(key).inspect}"
  end

  # Every context serves the same experiment variant, by peek and by
  # payload: the ledger's row, or the fail value once a claim failed.
  def check_every_context(trail, state)
    expected = state[:failed].include?(:home_hero) ? fail_variant[:home_hero] : row(:home_hero)
    return unless expected

    contexts.each do |each|
      served = [ StandardFlags.peek(:home_hero, for: each).variant, StandardFlags.payload(:web, for: each)["home_hero"] ]
      expect(served).to eq([ expected, expected ]), "#{trail}: #{each.client.platform} serves #{served.inspect}, expected #{expected}"
    end
    return unless state[:failed].include?(:split_checkout)

    contexts.each do |each|
      expect(StandardFlags.peek(:split_checkout, for: each).variant).to eq("off"), "#{trail}: #{each.client.platform} split_checkout after failure"
    end
  end

  it "records a value recurring after a different one within one batch (iOS, Android, web)" do
    found = StandardFlags.evaluations(:split_checkout, for: contexts)
    expect(found.values.map { |e| [ e.variant, e.exposure ] }).to eq([ %w[on fresh], %w[off fresh], %w[on fresh] ].map { |v, x| [ v, x.to_sym ] })
    expect(row(:split_checkout)).to eq("on")
    counts_match_rows(:split_checkout)
  end

  it "serves the fail value to every context of a unit once a claim through one failed" do
    Rails.application.executor.wrap do
      id = (1..100).find { |n| StandardFlags.peek(:home_hero, for: for_account(n)).variant != "control" }
      ios, android, web = %w[ios android web].map { |platform| for_account(id, client: { platform: platform }) }
      allow(store).to receive(:claim_exposures).and_raise(StandardFlags::Runtime::StoreError, "exposure write failed: IOError")
      expect(StandardFlags.evaluate(:home_hero, for: ios)).to have_attributes(variant: "control", reason: "ERROR")
      expect([ StandardFlags.peek(:home_hero, for: android).variant, StandardFlags.payload(:web, for: android)["home_hero"],
               StandardFlags.peek(:home_hero, for: web).variant ]).to eq(%w[control control control])
      expect(StandardFlags.evaluate(:home_hero, for: android)).to have_attributes(variant: "control", exposure: nil)
      expect(store.exposure_rows(:home_hero)).to be_empty
    end
  end

  (1..12).each do |seed|
    it "keeps every context of a unit in step with the ledger (seed #{seed})" do
      expect(run_steps(seed)).to eq(40)
    end
  end

  it "re-records a non-sticky value asked again after another context replaced it (iOS, Android, iOS)" do
    Rails.application.executor.wrap do
      ios, android, = contexts
      expect(StandardFlags.evaluate(:split_checkout, for: ios)).to have_attributes(value: true, exposure: :fresh)
      expect(StandardFlags.evaluate(:split_checkout, for: android)).to have_attributes(value: false, exposure: :fresh)
      expect(StandardFlags.evaluate(:split_checkout, for: ios)).to have_attributes(value: true, exposure: :fresh)
      expect(row(:split_checkout)).to eq("on")
    end
  end

  it "serves a winner adopted through one context to a context peeked before the claim" do
    Rails.application.executor.wrap do
      ios, android, = contexts
      hashed = StandardFlags.peek(:home_hero, for: ios).variant
      winner = (variants - [ hashed ]).first
      allow(store).to receive(:claim_exposures).and_wrap_original do |original, **args|
        store.put_exposure(:home_hero, unit: :account, unit_key: "7", value: winner)
        original.call(**args)
      end
      expect(StandardFlags.evaluate(:home_hero, for: android)).to have_attributes(variant: winner, exposure: :existing)
      expect(StandardFlags.peek(:home_hero, for: ios).variant).to eq(winner)
      expect(StandardFlags.payload(:web, for: ios)["home_hero"]).to eq(winner)
    end
  end
end
