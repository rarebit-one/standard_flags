# Shared pieces for the Restore specs.
module RestoreHelpers
  # Stands in for standard_audit's audit_logs on MemoryStore: records each
  # write-path event's payload, as JSON, with the time it was published, and
  # answers AuditTrail#rule_states from them.
  class RecordingTrail
    attr_reader :rows

    def initialize
      @rows = []
      @subscriber = ActiveSupport::Notifications.subscribe(/\Astandard_flags\.(flag|cohort)\./) do |name, *, payload|
        @rows << [ Time.now, name, JSON.parse(JSON.generate(payload.except(:actor))) ]
      end
    end

    def stop
      ActiveSupport::Notifications.unsubscribe(@subscriber)
    end

    # Through AuditTrail itself, over the rows recorded by `at`, newest
    # first, as standard_audit's query API would return them.
    def rule_states(at)
      rows = @rows.select { |time, name, _| time <= at && StandardFlags::AuditTrail::RULE_EVENTS.include?(name) }.reverse
      # Not AuditTrail.new: specs stub it to return this trail.
      StandardFlags::AuditTrail.allocate.tap { |trail| trail.send(:initialize, Log.new(rows)) }.rule_states(at)
    end

    def purged_by_clears(after)
      rows = @rows.select { |time, name, _| time > after && name == StandardFlags::AuditTrail::CLEARED_EVENT }.reverse
      StandardFlags::AuditTrail.allocate.tap { |trail| trail.send(:initialize, Log.new(rows)) }.purged_by_clears(after)
    end

    # The query calls AuditTrail#rule_states makes, over rows already
    # filtered and ordered.
    Log = Struct.new(:rows) do
      def where(*, **) = self
      def reverse_chronological = self
      def pluck(*columns) = rows.map { |time, name, metadata| columns.map { |c| { occurred_at: time, event_type: name, metadata: metadata }.fetch(c) } }
    end
  end

  # A time after everything so far and before anything after.
  def checkpoint
    sleep 0.01
    Time.now.tap { sleep 0.01 }
  end
end

RSpec.configure { |config| config.include RestoreHelpers }
