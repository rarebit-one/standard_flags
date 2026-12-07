module StandardFlags
  # The result of evaluating one flag, in the OpenFeature shape.
  #
  # * `value`          — true/false for flag, kill_switch and compat; a Symbol
  #                      for a mode; a String for an experiment.
  # * `variant`        — the value as a string ("on"/"off" for booleans).
  # * `reason`         — one of StandardFlags::Reason.
  # * `error_code`     — one of StandardFlags::ErrorCode, only when reason is ERROR.
  # * `rule_id`        — which part of a runtime rule decided: "allow",
  #                      "deny", "cohort:<key>", "segment:<name>", "percentage",
  #                      "variants", "fallthrough" or "stopped". nil otherwise.
  # * `source_env_var` — the NAME of the environment variable that decided the
  #                      value, never its contents.
  # * `exposure`       — what asking for the value recorded in the exposure
  #                      ledger: `:fresh` (this call claimed the unit's
  #                      exposure), `:existing` (an earlier one stands), or
  #                      nil (nothing to record: a peek, a payload, a pin, an
  #                      override, a flag that logs no exposures, a value no
  #                      split decided, or a failed write).
  Evaluation = Data.define(:key, :value, :variant, :reason, :error_code, :rule_id, :source_env_var, :exposure) do
    def initialize(exposure: nil, **attributes)
      super
    end

    def self.build(definition, value, reason:, error_code: nil, rule_id: nil, source_env_var: nil)
      new(
        key: definition.key,
        value: value,
        variant: definition.variant_for(value),
        reason: reason,
        error_code: error_code,
        rule_id: rule_id,
        source_env_var: source_env_var
      )
    end

    def self.not_found(key)
      new(
        key: key, value: nil, variant: nil, reason: Reason::ERROR,
        error_code: ErrorCode::FLAG_NOT_FOUND, rule_id: nil, source_env_var: nil
      )
    end

    def error?
      reason == Reason::ERROR
    end

    def pinned?
      !source_env_var.nil?
    end

    # Whether this call claimed the unit's first exposure: when to stamp a
    # funnel with the variant.
    def fresh?
      exposure == :fresh
    end
  end
end
