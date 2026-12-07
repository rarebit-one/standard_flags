module StandardFlags
  module Operations
    # One proposed write, as `config.validate_write` sees it. Built inside
    # the operation's transaction once the change is made and before its
    # audit row, so `after` is exactly what would commit.
    #
    # * operation  — "ramp", "set_value", "restore", ...
    # * event      — the event it would publish ("standard_flags.flag.ramped")
    # * key        — the flag key Symbol, or nil for a cohort operation
    # * cohort     — the cohort key String, or nil for a flag operation
    # * definition — the flag's Definition, or nil for a cohort operation
    # * actor, reason
    # * before, after — the rule's (or cohort's) audit state, as in the
    #   audit row: Symbol keys, values in their stored form ("on", "off",
    #   "sensor"). `after` is nil for ClearRule (`standard_flags.flag.cleared`,
    #   which deletes the rule), and so are `status` and the event payload's
    #   `revision`.
    # * details    — what else the operation reports: `started:` for
    #   SetValue, `unit:`/`value:`/counts for members, `cohort:` for
    #   AttachCohort, `restored_to:` for Restore. Never unit keys.
    Change = Data.define(:operation, :event, :key, :cohort, :definition, :actor, :reason, :before, :after, :details) do
      # Every value the rule can serve after the change, whether or not its
      # status serves it now: the stop, fallthrough and rollout values (an
      # on/off flag's percentage with no rollout value serves "on", as the
      # resolver does), variants with weight, attached cohorts' values,
      # segment values, and the value members are being added with. Values
      # on members already stored are not in the audit state and are not
      # listed. Empty for a cohort operation.
      def values
        return [] if key.nil?

        state = after || {}
        weighted = (state[:variant_weights] || {}).filter_map { |variant, weight| variant.to_s if weight.to_i.positive? }
        attached = Array(state[:cohorts]).map { |a| a["value"] || a[:value] }
        segments = Array(state.dig(:conditions, "segments")).map { |s| s["value"] || s[:value] }
        member = details[:value] if details.key?(:value)
        [ state[:stop_value], state[:fallthrough_value], rollout(state), *weighted, *attached, *segments, member ]
          .compact.map(&:to_s).uniq
      end

      # The status after the change ("draft", "running", ...), or nil for a
      # cohort operation.
      def status
        key && after && after[:status]
      end

      private

      # What a percentage serves: its rollout value, or "on" for an on/off
      # flag without one (Resolver#default_rollout_value).
      def rollout(state)
        return state[:rollout_value] unless state[:rollout_value].nil? && !state[:percentage_bps].nil?

        "on" if definition&.boolean? && (state[:variant_weights] || {}).empty?
      end
    end

    # Runs `config.validate_write` for one write. @api private
    module WritePolicy
      GENERIC = "refused by config.validate_write".freeze

      module_function

      # Raises Failure(:refused) unless the hook allows the change. A hook
      # that raises refuses (fail closed) and is reported.
      def check!(change)
        hook = StandardFlags.config.validate_write
        return unless hook

        messages = begin
          refusals(hook.call(change), change)
        rescue StandardError => e
          Reporting.report(e, operation: change.operation, **target(change))
          [ "config.validate_write raised #{e.class}" ]
        end
        return if messages.empty?

        name = change.key ? ":#{change.key}" : "cohort #{change.cohort.inspect}"
        raise Failure.new(:refused, "#{change.operation} on #{name} refused: #{messages.join('; ')}")
      end

      # nil, true or an empty Array allow; false, a String or an Array of
      # Strings refuse. Anything else refuses too, and is reported once as
      # a malformed verdict.
      def refusals(verdict, change)
        return [] if verdict.nil? || verdict == true || verdict == []
        return malformed(verdict, change) unless verdict == false || verdict.is_a?(String) || (verdict.is_a?(Array) && verdict.all?(String))

        messages = verdict == false ? [] : Array(verdict).reject { |m| m.strip.empty? }
        messages.empty? ? [ GENERIC ] : messages
      end

      def malformed(verdict, change)
        type = verdict.class.name
        Reporting.once(:malformed_verdict, :validate_write, type) do
          Reporting.report(Error.new("config.validate_write returned a #{type}; return nil or true to allow, " \
                                     "false, a message or an Array of messages to refuse"), operation: change.operation, **target(change))
        end
        [ "config.validate_write returned a #{type}, which refuses" ]
      end

      def target(change)
        change.key ? { flag: change.key.to_s } : { cohort: change.cohort }
      end
    end
  end
end
