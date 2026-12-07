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

  # Arms the next claim of home_hero to lose: another writer records a
  # variant this process wouldn't serve, just before the claim runs.
  def arm_competitor(competing)
    competing[:armed] = true
  end

  def run_steps(seed, steps: 40)
    random = Random.new(seed)
    competing = { armed: false }
    allow(store).to receive(:claim_exposures).and_wrap_original do |original, **args|
      if competing[:armed] && args[:replace] == false
        competing[:armed] = false
        competing[:fired] = true
        hashed = StandardFlags.peek(:home_hero, for: contexts.first).variant
        store.put_exposure(:home_hero, unit: :account, unit_key: "7", value: (variants - [ hashed ]).sample(random: random))
      end
      original.call(**args)
    end

    Rails.application.executor.wrap do
      steps.times do |step|
        context = contexts.sample(random: random)
        key = %i[home_hero split_checkout].sample(random: random)
        before = row(key)
        competing[:fired] = false
        trail = "seed #{seed}, step #{step}: #{key} on #{context.client.platform}"
        case random.rand(6)
        when 0, 1
          evaluation = StandardFlags.evaluate(key, for: context)
          expect(row(key)).to eq(evaluation.variant), "#{trail}: asked #{evaluation.variant}, ledger #{row(key).inspect}"
          # An adopted winner stood before this ask's claim ran.
          expected = before == evaluation.variant || competing[:fired] ? :existing : :fresh
          expect(evaluation.exposure).to eq(expected), "#{trail}: exposure #{evaluation.exposure.inspect}, ledger was #{before.inspect}"
        when 2
          StandardFlags.peek(key, for: context)
          expect(row(key)).to eq(before), "#{trail}: a peek changed the ledger"
        when 3
          StandardFlags.payload(:web, for: context)
          expect(row(key)).to eq(before), "#{trail}: a payload changed the ledger"
        when 4
          batch = Array.new(random.rand(2..4)) { contexts.sample(random: random) }
          found = StandardFlags.evaluations(key, for: batch.each_with_index.map { |each, i| StandardFlags::Context.new(actors: each.actors, client: each.client.to_h.merge(build: i.to_s)) })
          check_batch(trail, key, before, found.values, competing)
        else
          arm_competitor(competing)
        end

        counts_match_rows(:home_hero)
        counts_match_rows(:split_checkout)
        next unless (recorded = row(:home_hero))

        contexts.each do |each|
          served = [ StandardFlags.peek(:home_hero, for: each).variant, StandardFlags.payload(:web, for: each)["home_hero"] ]
          expect(served).to eq([ recorded, recorded ]), "#{trail}: #{each.client.platform} serves #{served.inspect}, ledger #{recorded}"
        end
      end
    end
    steps
  end

  # Items in order: each reports :fresh exactly when it moved the row (an
  # adopted winner stood before), and the row ends at the last value.
  def check_batch(trail, key, before, evaluations, competing)
    current = before
    evaluations.each_with_index do |evaluation, i|
      expected = current == evaluation.variant || (key == :home_hero && competing[:fired]) ? :existing : :fresh
      expect(evaluation.exposure).to eq(expected), "#{trail}: batch item #{i} #{evaluation.variant} #{evaluation.exposure.inspect}, row was #{current.inspect}"
      current = evaluation.variant
    end
    expect(row(key)).to eq(current), "#{trail}: batch served #{evaluations.map(&:variant).inspect}, ledger #{row(key).inspect}"
  end

  it "records a value recurring after a different one within one batch (iOS, Android, web)" do
    found = StandardFlags.evaluations(:split_checkout, for: contexts)
    expect(found.values.map { |e| [ e.variant, e.exposure ] }).to eq([ %w[on fresh], %w[off fresh], %w[on fresh] ].map { |v, x| [ v, x.to_sym ] })
    expect(row(:split_checkout)).to eq("on")
    counts_match_rows(:split_checkout)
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
