require "standard_flags"

# RSpec support for host apps. In `spec/rails_helper.rb`:
#
#   require "standard_flags/rspec"
#
# Then, in any example:
#
#   with_flag(:new_checkout, true) { ... }       # for the block
#   with_flag(:new_checkout, true)               # for the rest of the example
#   with_mode(:strict_gates, :sensor) { ... }
#   with_variant(:home_hero, "treatment") { ... }
#
#   it "shows the new checkout", flags: { new_checkout: true } do ... end
#
# Runtime rules, held in an in-memory store for the example (no database,
# whatever the app's own runtime configuration):
#
#   with_rule(:new_checkout, percentage: 5_000)              # running, 50%
#   with_rule(:new_checkout, status: :paused)
#   with_members(:new_checkout, account, value: false)       # a deny
#   with_cohort(:staff, unit: :account, members: [ a, b ])
#   with_rule(:new_checkout, cohorts: { staff: true })
#
# Exposures (experiments, and `log_exposure:` flags) claimed by a block:
#
#   expect { StandardFlags.variant(:home_hero, for: account) }.to log_exposure(:home_hero)
#   expect { visit root_path }.to log_exposure(:home_hero, value: "savings").times(1)
#   expect { StandardFlags.peek(:home_hero, for: account) }.not_to log_exposure(:home_hero)
#
# A table proving a flag reads a legacy variable as the code it replaces did
# (StandardFlags::Testing::LegacyEquivalence):
#
#   expect_legacy_equivalence(:ai_assistant, var: "ACME_LEGACY_DISABLED", values: [ nil, "true", "1" ],
#                             environments: %w[staging production]) { |value, _env| value != "true" }
#
# Overrides are the first evaluation layer, so they beat `forbidden_in:`
# guards, ENV pins and defaults: prove a guard with a real ENV pin, not an
# override. Runtime rules sit below overrides and pins, so `with_flag` beats
# `with_rule`. Unknown keys and values outside the declaration raise, unknown
# keys raise on read (strict mode), and everything resets around each example.
#
# Any of these may be set in the example, in a `before` hook, or in an
# `around` hook that wraps `example.run`:
#
#   around { |example| with_flag(:new_checkout, true) { example.run } }
module StandardFlags
  module TestHelpers
    def with_flag(key, value, &)
      apply_override(key, value, Definition::BOOLEAN_KINDS, &)
    end

    def with_mode(key, value, &)
      apply_override(key, value, :mode, &)
    end

    def with_variant(key, value, &)
      apply_override(key, value, :experiment, &)
    end

    # See StandardFlags::Testing.rule for the options.
    def with_rule(key, **options)
      StandardFlags::Testing.rule(key, **options)
    end

    def with_members(key, units, value: true, expires_at: nil)
      StandardFlags::Testing.members(key, units, value: value, expires_at: expires_at)
    end

    def with_cohort(key, unit:, members: [], expires_at: nil, archived: false)
      StandardFlags::Testing.cohort(key, unit: unit, members: members, expires_at: expires_at, archived: archived)
    end

    # A block matcher: the block claimed at least one exposure of `key`
    # (with `value:`, of that value; with `.times(n)`, exactly n). It counts
    # `exposure.standard_flags` events, which fire for fresh claims only, so
    # asking again for an exposed unit doesn't count.
    def log_exposure(key, value: nil)
      LogExposureMatcher.new(key, value: value)
    end

    # Fails, printing the table, unless the flag answers as the old reader
    # (the block) does for every value of `var` in every environment. See
    # StandardFlags::Testing::LegacyEquivalence.
    #
    #   expect_legacy_equivalence(:ai_assistant, var: "ACME_LEGACY_DISABLED", values: [ nil, "true", "1" ],
    #                             environments: %w[staging production]) { |value, _env| value != "true" }
    def expect_legacy_equivalence(key, var:, values:, environments:, &old_reader)
      table = StandardFlags::Testing::LegacyEquivalence.check(key, var: var, values: values, environments: environments, &old_reader)
      expect(table.mismatches).to be_empty, -> { "#{key} differs from the legacy reader of #{var}:\n#{table.render}" }
      table
    end

    private

    def apply_override(key, value, kind, &block)
      return StandardFlags::Testing.with({ key => value }, kind: kind, &block) if block

      StandardFlags::Testing.override(key, value, kind: kind)
    end
  end

  # See TestHelpers#log_exposure.
  class LogExposureMatcher
    EVENT = "exposure.standard_flags".freeze

    def initialize(key, value:)
      @key = key.to_sym
      @value = value&.then { |v| StandardFlags::Runtime.wire(v) }
      @count = nil
    end

    def times(count)
      @count = count
      self
    end

    def supports_block_expectations?
      true
    end

    def matches?(block)
      found = capture(block)
      @count ? found == @count : found.positive?
    end

    def does_not_match?(block)
      raise ArgumentError, "log_exposure(...).times is not supported with not_to" if @count

      capture(block).zero?
    end

    def failure_message
      "expected the block to log #{@count ? "#{@count} " : ''}#{description_of_exposure}, but it logged #{@found}" + others
    end

    def failure_message_when_negated
      "expected the block not to log #{description_of_exposure}, but it logged #{@found}"
    end

    def description
      "log #{description_of_exposure}"
    end

    private

    def capture(block)
      @events = []
      callback = ->(*, payload) { @events << payload }
      ActiveSupport::Notifications.subscribed(callback, EVENT) { block.call }
      @found = @events.count { |payload| payload[:key] == @key && (@value.nil? || payload[:value] == @value) }
    end

    def description_of_exposure
      "an exposure of :#{@key}#{" to #{@value.inspect}" if @value}"
    end

    def others
      seen = @events.map { |payload| ":#{payload[:key]} = #{payload[:value].inspect}" }
      seen.empty? ? " (no exposures at all)" : " (exposures: #{seen.join(', ')})"
    end
  end

  # Wires the helpers into an RSpec configuration. `require
  # "standard_flags/rspec"` calls it on RSpec's own; call it directly only
  # for a custom or sandboxed configuration.
  #
  # The reset is an `around` hook, not `before`/`after`: config-level
  # `around` hooks wrap every group-level one, and `before` hooks run inside
  # `example.run`, so a reset in `before` would discard what a spec's own
  # `around { |ex| with_flag(:x, true) { ex.run } }` had just set. `flags:`
  # metadata is applied in `before`, so it works as before and wins over an
  # `around` override of the same key.
  module RSpecSupport
    module_function

    def install(config)
      config.include TestHelpers
      config.around { |example| RSpecSupport.isolate(example) }
      config.before { |example| RSpecSupport.apply_metadata(example) }
    end

    def isolate(example)
      unless Testing.overrides.empty? && Testing.runtime_store.nil?
        raise Error, "standard_flags test overrides were set before the example started (in before(:context), " \
                     "at load time, or in a config.around hook registered before require \"standard_flags/rspec\"); " \
                     "they would be discarded. Set them inside the example, in a before hook, or in a group-level around hook"
      end

      Testing.reset!
      example.run
    ensure
      Testing.reset!
    end

    def apply_metadata(example)
      Array(example.metadata[:flags]).each { |key, value| Testing.override(key, value) }
    end
  end
end

StandardFlags::Testing.activate!
StandardFlags.config.strict = true

RSpec.configure { |config| StandardFlags::RSpecSupport.install(config) }
