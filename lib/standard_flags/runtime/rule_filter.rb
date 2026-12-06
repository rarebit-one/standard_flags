module StandardFlags
  module Runtime
    # Applies `config.rule_filter` to stored rules as they load. A dropped
    # rule is left out of the snapshot, so its flag serves as if no rule
    # were stored (the code default), and is listed in `Runtime.status`
    # (`dropped:` and a warning), so the health check and diagnostics show
    # it. Each drop emits `rule_dropped.standard_flags` once per process per
    # flag and message.
    #
    # Only nil and true keep a rule; false or a message drop it, and any
    # other answer drops it too and is reported once as malformed. A filter
    # that raises is reported once and drops the rule (fail closed), except
    # for a kill switch: dropping a switch thrown from the database would
    # switch the feature back on, so its stored rule is kept (fail open) and
    # the health check warns.
    #
    # @api private
    module RuleFilter
      GENERIC = "refused by config.rule_filter".freeze

      module_function

      # [kept rules, { key => message } for those dropped, { key => message }
      # for kill switches kept because the filter raised].
      def apply(rules, filter: StandardFlags.config.rule_filter, registry: StandardFlags.registry)
        return [ rules, {}.freeze, {}.freeze ] unless filter

        dropped = {}
        failed = {}
        kept = rules.reject do |rule|
          definition = registry[rule.key]
          message = begin
            verdict(filter.call(rule, definition), rule)
          rescue StandardError => e
            Reporting.once(:rule_filter, rule.key, e.class.name) { Reporting.report(e, flag: rule.key.to_s, runtime: "rule_filter") }
            raised = "config.rule_filter raised #{e.class}"
            if definition&.kill_switch?
              failed[rule.key] = raised
              nil
            else
              raised
            end
          end
          next false unless message

          dropped[rule.key] = message
          Reporting.once(:rule_dropped, rule.key, message) { Reporting.instrument(:rule_dropped, key: rule.key, reason: message) }
          true
        end
        [ kept, dropped.freeze, failed.freeze ]
      end

      # nil to keep the rule, else why it was dropped.
      def verdict(result, rule)
        return if result.nil? || result == true
        return GENERIC if result == false
        return (result.strip.empty? ? GENERIC : result) if result.is_a?(String)

        type = result.class.name
        Reporting.once(:malformed_verdict, :rule_filter, type) do
          Reporting.report(Error.new("config.rule_filter returned a #{type}; return nil or true to keep a rule, " \
                                     "false or a message to drop it"), flag: rule.key.to_s, runtime: "rule_filter")
        end
        "config.rule_filter returned a #{type}, which drops"
      end

      def message(key, reason)
        "runtime rule for :#{key} was dropped at load (#{reason}); the flag serves as if no rule were stored"
      end

      def kept_message(key, reason)
        "#{reason} for kill switch :#{key}; its stored rule was kept (a kill switch's filter fails open)"
      end
    end
  end
end
