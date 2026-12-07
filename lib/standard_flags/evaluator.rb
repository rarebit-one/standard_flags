module StandardFlags
  # Turns (registry, key, context) into an Evaluation.
  #
  # Errors are isolated per flag: anything raised while resolving one flag
  # returns that flag's `fail:` value with reason ERROR, reports once through
  # Rails.error, and leaves every other flag alone.
  #
  # `expose: true` is the asking path (`variant`, `evaluate`, `on?`): when a
  # running rule's split decided a flag that logs exposures, the unit's
  # exposure is claimed (StandardFlags::Exposures). Every other caller
  # (peek, payloads, OFREP, snapshots, operator tools) records nothing.
  #
  # @api private
  module Evaluator
    # What the memo keeps per flag and context: the evaluation, what the
    # exposure ledger would record for it (a Runtime::Candidate, or nil),
    # and the `[rule id, unit key]` whose ledger row it depends on (or nil).
    Resolution = Data.define(:evaluation, :candidate, :ledger) do
      def initialize(ledger: nil, **attributes)
        super
      end

      # `ledger` holds a unit key: never printed.
      def inspect
        "#<StandardFlags::Evaluator::Resolution evaluation=#{evaluation.inspect} candidate=#{candidate.inspect}" \
          "#{" ledger_rule=#{ledger.first.inspect}" if ledger}>"
      end
      alias_method :to_s, :inspect

      def pretty_print(q)
        q.text(inspect)
      end
    end

    module_function

    def evaluate(registry, key, context, expose: false)
      key = key.to_sym
      definition = registry[key]
      return unknown(registry, key) unless definition

      memo_key, resolution = resolution(registry, definition, context)
      evaluation = expose && resolution.candidate ? Exposures.expose(registry, definition, resolution, memo_key) : resolution.evaluation
      Runtime.track_compat(definition, context) if definition.compat_window?
      sample(evaluation)
      evaluation
    end

    # [memo key, Resolution], memoised for the unit of work. A resolution
    # that depends on a ledger row is indexed under it, so a write to that
    # row drops it (Exposures.invalidate).
    def resolution(registry, definition, context)
      memo_key = memo_key(registry, definition, context)
      resolved = Memo.fetch(memo_key) do
        Exposures.adjust(resolve(registry, definition, context)).tap { |found| Exposures.index(found.ledger, memo_key) }
      end
      [ memo_key, resolved ]
    end

    # With runtime rules on, or a static rule, the answer depends on the
    # flag's unit key, which a unit's `key:` can derive from something other
    # than the actor's id; so the resolved key joins the memo key.
    def memo_key(registry, definition, context)
      key = [ definition.key, context.cache_key ]
      return key unless definition.unit && (Runtime.enabled? || registry.static_rule(definition.key))

      key + [ Runtime.unit_key(registry, definition, context) ]
    rescue StandardError
      key + [ Runtime::UNRESOLVED ]
    end

    def resolve(registry, definition, context)
      trail = Resolvers::Trail.new
      request = Resolvers::Request.new(
        registry: registry,
        definition: definition,
        context: context,
        env_name: (context.env || registry.current_env).to_s,
        env: StandardFlags.config.env_source,
        trail: trail
      )
      Resolvers::CHAIN.each do |resolver|
        evaluation = resolver.call(request)
        return Resolution.new(evaluation: evaluation, candidate: candidate(trail.candidate, evaluation), ledger: trail.ledger) if evaluation
      end
    rescue StandardError => e
      Reporting.once(:error, definition.key, e.class.name) { Reporting.report(e, flag: definition.key.to_s) }
      Resolution.new(evaluation: Evaluation.build(definition, definition.fail_value, reason: Reason::ERROR, error_code: ErrorCode::GENERAL),
                     candidate: nil)
    end

    # A candidate stands only when the evaluation it came with served; one
    # left without a value (a unit outside a logging flag's percentage)
    # records whatever was served instead: the fallthrough or code default.
    def candidate(candidate, evaluation)
      return nil if candidate.nil? || evaluation.error?

      candidate.value.nil? ? candidate.with(value: Runtime.wire(evaluation.value)) : candidate
    end

    def unknown(registry, key)
      message =
        if registry.tombstoned?(key)
          "flag :#{key} was removed on #{registry.tombstones[key].removed.iso8601}"
        else
          "unknown flag :#{key}; declare it in config/flags.rb"
        end
      raise UnknownFlag, message if StandardFlags.config.strict?

      Reporting.once(:unknown, key) { Reporting.report(UnknownFlag.new(message), flag: key.to_s) }
      Evaluation.not_found(key)
    end

    def sample(evaluation)
      rate = StandardFlags.config.evaluate_sample_rate.to_f
      return unless rate.positive? && (rate >= 1 || rand < rate)

      Reporting.instrument(:evaluate, evaluation.to_h)
    end
  end
end
