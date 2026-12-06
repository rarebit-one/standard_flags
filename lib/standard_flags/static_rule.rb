module StandardFlags
  # A runtime rule declared in code (config/flags.rb) instead of stored:
  #
  #   static_rule :new_checkout, status: :running, percentage_bps: 2_500
  #   static_rule :strict_gates, status: :running, fallthrough_value: :sensor, platforms: %w[ios]
  #   static_rule :ai_assistant, status: :stopped, stop_value: false, precedence: :under
  #
  # It is evaluated exactly as a stored rule is (Runtime::Resolver), in the
  # same place in the chain (below the ENV pin, above the code default), and
  # needs no database: with runtime rules off, or before the store has ever
  # loaded, it still serves. It has no members and attaches no cohorts
  # (those live in the store). Its salt is the flag's `bucketing:` salt,
  # else the flag key, so every process buckets a unit the same way.
  #
  # `precedence:` says how it sits beside a stored rule for the same flag:
  #
  # * `:over` (the default) — the static rule always decides; a stored rule
  #   for the flag is never served (diagnostics warn about it), and every
  #   write to the flag is refused (:static_rule), since it would change
  #   nothing.
  # * `:under` — a stored rule that is running or stopped decides; with no
  #   stored rule, or a draft or paused one, the static rule does. Writes go
  #   to the stored rule as usual, so an operator can override the code (a
  #   kill switch thrown at runtime, say), and pausing hands back to it.
  #
  # Validated when the registry builds, as Start validates a stored rule.
  class StaticRule
    PRECEDENCES = %i[over under].freeze
    STATUSES = %w[running stopped].freeze
    ATTRIBUTES = %i[status percentage_bps rollout_value variant_weights fallthrough_value stop_value
                    platforms versions builds segments precedence].freeze

    # Builds and checks one declaration against `registry` (which has the
    # flag and its unit). Raises DefinitionError.
    def self.declare(key, attributes, registry)
      key = key.to_sym
      fail = ->(message) { raise DefinitionError, "static_rule :#{key} #{message}" }
      definition = registry[key] || fail.call("names no declared flag")
      unknown = attributes.keys.map(&:to_sym) - ATTRIBUTES
      fail.call("has unknown attribute(s): #{unknown.map(&:inspect).join(', ')}") unless unknown.empty?

      attributes = attributes.transform_keys(&:to_sym)
      precedence = attributes.fetch(:precedence, :over).to_sym
      fail.call("precedence: must be one of #{PRECEDENCES.inspect}") unless PRECEDENCES.include?(precedence)

      rule = build_rule(definition, attributes, registry)
      fail.call("status: must be one of #{STATUSES.join('/')}") unless STATUSES.include?(rule.status)
      Operations::Validation.rule!(definition, rule, registry, {})
      new(rule, precedence)
    rescue Operations::Failure => e
      fail.call(e.message)
    end

    def self.build_rule(definition, attributes, registry)
      validate = Operations::Validation
      value = ->(name) { attributes[name].nil? ? nil : validate.value!(definition, attributes[name], name.to_s) }
      conditions = {
        "platforms" => Array(attributes[:platforms]).map { |platform| platform.to_s.downcase },
        "versions" => (attributes[:versions] || {}).to_h { |platform, range| [ platform.to_s.downcase, validate.version_range!(range) ] },
        "builds" => (attributes[:builds] || {}).to_h { |platform, range| [ platform.to_s.downcase, validate.build_range!(range) ] },
        "segments" => (attributes[:segments] || {}).map { |name, served| { "name" => name.to_s, "value" => validate.value!(definition, served, "segment #{name}'s value") } }
      }.reject { |_, condition| condition.empty? }
      validate.unit!(definition, registry, "segments") if conditions.key?("segments")
      weights = attributes[:variant_weights]
      Runtime::Rule.build(
        key: definition.key, status: attributes.fetch(:status, :running).to_s,
        hash_version: definition.bucketing&.version || 2, salt: definition.bucketing&.salt || definition.key.to_s,
        percentage_bps: attributes[:percentage_bps].nil? ? nil : validate.bps!(attributes[:percentage_bps]),
        rollout_value: value.call(:rollout_value), variant_weights: weights.nil? ? {} : validate.weights!(definition, weights),
        fallthrough_value: value.call(:fallthrough_value), stop_value: value.call(:stop_value), conditions: conditions
      )
    end

    attr_reader :rule, :precedence

    def initialize(rule, precedence)
      @rule = rule
      @precedence = precedence
      freeze
    end

    # The rule that decides for this flag, given the stored one (or nil).
    def pick(stored)
      return rule if precedence == :over || stored.nil?

      stored.running? || stored.stopped? ? stored : rule
    end

    def over?
      precedence == :over
    end
  end
end
