module StandardFlags
  # The evaluation layers, walked top to bottom until one answers. The order
  # is fixed and gates are never OR'd together:
  #
  #   1. TestOverride — `with_flag` and friends; inert outside tests.
  #   2. Guard        — `forbidden_in:` forces the off value.
  #   3. EnvPin       — STANDARD_FLAGS_<KEY>, then legacy `env:` names.
  #   4. RuntimeRule  — the flag's stored rule, when runtime rules are on.
  #   5. CodeDefault  — the registry default for the current environment
  #                     (and the client's platform, with platform_default:).
  #
  # Test overrides beat guards, so a spec proving a `forbidden_in:` guard
  # must use a real ENV pin, not `with_flag`.
  #
  # Runtime rules sit below the pin, so an ENV pin keeps beating the
  # database and works with it down. See Runtime::Resolver.
  module Resolvers
    # `trail` (a Trail, or nil) is where the runtime layer leaves what the
    # exposure ledger should record for this evaluation.
    Request = Data.define(:registry, :definition, :context, :env_name, :env, :trail) do
      def initialize(trail: nil, **attributes)
        super
      end

      # The code default for this environment and the context's client.
      def code_default
        definition.default_for(env_name, context.client.platform)
      end
    end

    # Filled in by Runtime::Resolver: `candidate`, when a running rule's
    # split decided a flag that logs exposures (a Runtime::Candidate, or
    # nil); `ledger`, the `[rule id, unit key]` whose exposure row the
    # evaluation read or would record (or nil), so the memo can drop it when
    # that row changes.
    Trail = Struct.new(:candidate, :ledger) do
      # `ledger` holds a unit key: never printed.
      def inspect
        "#<StandardFlags::Resolvers::Trail candidate=#{candidate.inspect}#{" ledger_rule=#{ledger.first.inspect}" if ledger}>"
      end
      alias_method :to_s, :inspect

      def pretty_print(q)
        q.text(inspect)
      end
    end

    class TestOverride
      def call(request)
        return unless Testing.active?

        value = Testing.override_for(request.definition.key)
        return if value.equal?(Testing::NONE)

        Evaluation.build(request.definition, value, reason: Reason::STATIC)
      end
    end

    # Forbidden when the context's environment or the process's own
    # (`registry.current_env`) is, so a caller-supplied env can't relax it.
    class Guard
      def call(request)
        definition = request.definition
        return if definition.forbidden_in.empty?

        env_name = request.env_name
        env_name = request.registry.current_env unless definition.forbidden_in?(env_name)
        return unless definition.forbidden_in?(env_name)

        pin = ::StandardFlags::EnvPin.scan(definition, request.env).pin
        report(definition, env_name, pin) if pin && pin.value != definition.off_value
        Evaluation.build(definition, definition.off_value, reason: Reason::DISABLED)
      end

      private

      def report(definition, env_name, pin)
        Reporting.once(:forbidden, definition.key) do
          Reporting.instrument(:forbidden, key: definition.key, env: env_name, env_var: pin.var)
          Reporting.report(
            ForbiddenPin.new("#{pin.var} pins :#{definition.key} on in #{env_name}, where it is forbidden; forced off"),
            flag: definition.key.to_s, env_var: pin.var
          )
        end
      end
    end

    class EnvPin
      def call(request)
        definition = request.definition
        scan = ::StandardFlags::EnvPin.scan(definition, request.env)
        scan.rejected.each { |var| report_rejected(definition, var) }
        scan.legacy.each { |var| report_legacy(definition, var, shadowed: scan.shadowed_legacy.include?(var)) }
        return unless scan.pin

        Evaluation.build(definition, scan.pin.value, reason: reason(definition, scan.pin), source_env_var: scan.pin.var)
      end

      private

      def reason(definition, pin)
        definition.kill_switch? && pin.value == false ? Reason::KILL_SWITCH : Reason::ENV_PIN
      end

      def report_rejected(definition, var)
        Reporting.once(:pin_rejected, definition.key, var) do
          Reporting.instrument(:pin_rejected, key: definition.key, env_var: var, expected: definition.allowed_values)
          Reporting.report(
            PinRejected.new("#{var} is not a valid value for :#{definition.key} " \
                            "(expected one of #{definition.allowed_values.join('/')}); ignored"),
            flag: definition.key.to_s, env_var: var
          )
        end
      end

      def report_legacy(definition, var, shadowed:)
        # Keyed on whether the rename is still planned, so a process running
        # past env_legacy_until: logs the deprecation once more.
        planned = definition.legacy_planned?
        Reporting.once(:legacy_env, definition.key, var, planned) do
          payload = { key: definition.key, env_var: var, canonical: definition.canonical_env_var, shadowed: shadowed }
          payload[:planned_until] = definition.env_legacy_until.iso8601 if planned
          Reporting.instrument(:legacy_env, payload)
        end
      end
    end

    # The flag's `default:`, or its `platform_default:` for the context's
    # client platform.
    class CodeDefault
      def call(request)
        Evaluation.build(request.definition, request.code_default, reason: Reason::DEFAULT)
      end
    end

    CHAIN = [
      TestOverride.new,
      Guard.new,
      EnvPin.new,
      Runtime::Resolver.new,
      CodeDefault.new
    ].freeze
  end
end
