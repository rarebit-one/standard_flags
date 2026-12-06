module StandardFlags
  module Testing
    # A table proving a flag reads a legacy variable the way the code it
    # replaces did: for every value of the variable (nil for unset) in every
    # environment, the old reader's answer beside the flag's.
    #
    #   table = StandardFlags::Testing::LegacyEquivalence.check(
    #     :ai_assistant, var: "ACME_LEGACY_DISABLED",
    #     values: [ nil, "", "true", "TRUE", "1", "false" ], environments: %w[development staging production]
    #   ) { |value, environment| value != "true" }   # the old reader
    #   table.mismatches  # => [] when they agree
    #   puts table.render
    #
    # The flag is evaluated with only that variable set, through the guard,
    # the ENV pin, its static rule if it has one, and the code default
    # (reporting nothing): test overrides and stored runtime rules are left
    # out, since the table compares what the environment and the code
    # decide. Values compare in their stored form,
    # so `true` and "on" match.
    # In RSpec, `expect_legacy_equivalence` (StandardFlags::TestHelpers)
    # fails with the table when any row differs.
    class LegacyEquivalence
      Row = Data.define(:environment, :value, :legacy, :flag, :reason) do
        def match?
          Runtime.wire(legacy) == Runtime.wire(flag)
        end
      end

      # The guard and the pin without their once-per-process reports: a
      # table tries rejected values on purpose.
      class QuietGuard < Resolvers::Guard
        private

        def report(*) = nil
      end

      class QuietPin < Resolvers::EnvPin
        private

        def report_rejected(*) = nil
        def report_legacy(*) = nil
      end

      # A static rule is code, so it is part of what the table compares; a
      # stored rule is not.
      class StaticStep
        def call(request)
          static = request.registry.static_rule(request.definition.key)
          static && Runtime::Resolver::Decision.new(request, static.rule, Runtime::RuleSnapshot.empty).call
        end
      end

      CHAIN = [ QuietGuard.new, QuietPin.new, StaticStep.new, Resolvers::CodeDefault.new ].freeze

      attr_reader :key, :var, :rows

      def self.check(key, var:, values:, environments:, registry: StandardFlags.registry, &old_reader)
        raise ArgumentError, "pass the old reader as a block: { |value, environment| ... }" unless old_reader

        new(key, var: var, values: values, environments: environments, registry: registry, old_reader: old_reader)
      end

      def initialize(key, var:, values:, environments:, registry:, old_reader:)
        @key = key.to_sym
        @var = var.to_s
        definition = registry[@key] || raise(ArgumentError, "unknown flag :#{@key}")
        unless definition.env.include?(@var) || definition.canonical_env_var == @var
          raise ArgumentError, ":#{@key} does not read #{@var}; list it in env:"
        end

        @rows = environments.map(&:to_s).product(values.to_a).map do |environment, value|
          evaluation = evaluate(registry, definition, environment, value)
          Row.new(environment: environment, value: value, legacy: old_reader.call(value, environment),
                  flag: evaluation.value, reason: evaluation.reason)
        end.freeze
        freeze
      end

      def mismatches
        rows.reject(&:match?)
      end

      def match?
        mismatches.empty?
      end

      # A text table: environment, the variable's value, the old reader's
      # answer, the flag's, its reason, and `MISMATCH` where they differ.
      def render
        header = [ "environment", var, "legacy", "flag", "reason", "" ]
        table = [ header ] + rows.map do |row|
          [ row.environment, row.value.nil? ? "(unset)" : row.value.inspect, Runtime.wire(row.legacy).to_s,
            Runtime.wire(row.flag).to_s, row.reason, row.match? ? "" : "MISMATCH" ]
        end
        widths = header.each_index.map { |i| table.map { |cells| cells[i].length }.max }
        table.map { |cells| cells.each_with_index.map { |cell, i| cell.ljust(widths[i]) }.join("  ").rstrip }.join("\n")
      end

      private

      def evaluate(registry, definition, environment, value)
        env = value.nil? ? {} : { var => value }
        request = Resolvers::Request.new(registry: registry, definition: definition, context: Context.new(env: environment),
                                         env_name: environment, env: env)
        CHAIN.each do |resolver|
          evaluation = resolver.call(request)
          return evaluation if evaluation
        end
      end
    end
  end
end
