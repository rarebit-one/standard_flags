require "logger"

module StandardFlags
  module Notifiers
    # Writes one log line per event: warnings for rejected, forbidden and
    # legacy pins, info for sensor observations, debug for sampled
    # evaluations. Lines carry variable names, never their values.
    class Logger
      PREFIX = "[standard_flags]".freeze

      def initialize(logger = nil)
        @logger = logger
      end

      def call(event_name, payload)
        level, message = build(event_name.delete_suffix(".standard_flags"), payload)
        return unless level

        logger.public_send(level, "#{PREFIX} #{message}")
        message
      end

      private

      def build(event, payload)
        case event
        when "pin_rejected"
          [ :warn, "ignored #{payload[:env_var]} for :#{payload[:key]}: expected one of #{Array(payload[:expected]).join('/')}" ]
        when "forbidden"
          [ :warn, "#{payload[:env_var]} pins :#{payload[:key]} on in #{payload[:env]}, where it is forbidden; forced off" ]
        when "legacy_env" then [ payload[:planned_until] ? :info : :warn, legacy_message(payload) ]
        when "sensor"
          [ :info, "sensor :#{payload[:key]} (#{payload[:mode]}) observed#{" #{payload[:error_class]}" if payload[:error_class]}" ]
        when "evaluate"
          [ :debug, "evaluated :#{payload[:key]} = #{payload[:value].inspect} (#{payload[:reason]})" ]
        when "runtime_stale" then [ :warn, stale_message(payload) ]
        when "runtime_refresh"
          [ :debug, "loaded runtime rules at revision #{payload[:revision]} (#{payload[:rules]} rules)" ]
        when "rule_invalid"
          [ :warn, "runtime rule for :#{payload[:key]} #{payload[:error]}; serving its fail value" ]
        when "rule_dropped" then [ :warn, Runtime::RuleFilter.message(payload[:key], payload[:reason]) ]
        when "report_registry_full"
          [ :warn, "report registry full (#{payload[:limit]} entries); new warnings are no longer reported in this process" ]
        when "client_invalid"
          [ :debug, "ignored #{payload[:header]}: not a valid client #{payload[:field]}" ]
        when "public_targeting"
          [ :warn, Runtime.public_targeting_message(payload) ]
        when "exposure"
          [ :debug, "exposure of :#{payload[:key]} (#{payload[:unit]}) to #{payload[:value].inspect} in epoch #{payload[:epoch]}" ]
        when "exposures_reconciled" then [ :info, "reconciled exposure counts (#{payload[:rules]} rules corrected)" ]
        when "exposures_purged"
          [ :info, "purged #{payload[:deleted]} exposures past config.exposure_retention (#{payload[:rules]} rules)" ]
        when "plan_halted"
          [ :warn, "plan :#{payload[:plan]} on #{payload[:target]} halted (#{payload[:action]}, #{payload[:cause]}): #{payload[:reason]}" ]
        when "targeting_key_missing"
          [ :debug, "runtime rule for :#{payload[:key]} needs a :#{payload[:unit]} key and the context has none" ]
        end
      end

      def stale_message(payload)
        serving = payload[:loaded] ? "revision #{payload[:revision]} (#{payload[:age]}s old)" : "code defaults (never loaded)"
        "runtime rules could not refresh (#{payload[:error_class]}); serving #{serving}"
      end

      def legacy_message(payload)
        message = if payload[:planned_until]
          "legacy #{payload[:env_var]} for :#{payload[:key]} is planned for rename to #{payload[:canonical]} by #{payload[:planned_until]}"
        else
          "legacy #{payload[:env_var]} for :#{payload[:key]} is deprecated; rename it to #{payload[:canonical]}"
        end
        payload[:shadowed] ? "#{message} (currently ignored: another pin wins)" : message
      end

      def logger
        @logger || (defined?(::Rails) && ::Rails.respond_to?(:logger) && ::Rails.logger) || (@fallback ||= ::Logger.new($stdout))
      end
    end
  end
end
