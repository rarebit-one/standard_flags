module StandardFlags
  module Runtime
    # The runtime-rule layer of the evaluation chain, between the ENV pin and
    # the code default. Returns nil (so the code default serves) unless the
    # flag's rule decides: its stored rule (when runtime rules are on and the
    # snapshot has loaded), or its StaticRule declared in code, by the static
    # rule's precedence. A static rule serves with runtime rules off too.
    #
    # By status:
    #
    # * draft, paused — nil; a paused rule keeps its settings for Start.
    # * stopped       — `stop_value` for everyone (STATIC, "stopped").
    # * running       — the first of these that answers:
    #   1. direct memberships of this unit; one serving the off value (deny)
    #      wins over any other (TARGETING_MATCH, "deny" / "allow");
    #   2. attached cohorts the unit belongs to; one serving the off value
    #      wins, else the first in declared order ("cohort:<key>");
    #   3. segments, asked of `config.segment_resolver` ("segment:<name>"),
    #      never for an AnonymousContext;
    #   4. client conditions (platforms, version and build ranges for the
    #      client's platform, all of which must hold); when unmet, skip
    #      straight to the fallthrough;
    #   5. the percentage: a unit whose rollout bucket is below
    #      `percentage_bps` gets the variant weights' pick when there are
    #      weights ("variants"), else `rollout_value` ("percentage"), both
    #      SPLIT; with weights and no percentage, every unit gets a variant
    #      (a hash_version 1 rule can't have both: it fails the flag);
    #   6. `fallthrough_value` (TARGETING_MATCH, "fallthrough"), else nil.
    #
    # Exposures (StandardFlags::Exposures): before step 5 hashes a unit, a
    # sticky flag (an experiment) reads the unit's exposure in the rule's
    # current epoch and, when there is one, serves its value (SPLIT, with
    # the rule_id the split would have), so ramps and weight changes never
    # move an exposed unit; a failed read serves the fail value. A unit the
    # split decides leaves a Candidate on the request's trail for the
    # evaluator to claim when the value is asked for. Flags that log
    # exposures without being sticky also leave one for a unit outside the
    # percentage, recording what it is served instead. Stopped, paused and
    # draft rules, static rules, memberships, cohorts, segments and a
    # missing unit key leave none.
    #
    # A rule that needs the unit when the context has no key for it returns
    # the fallthrough (or the code default) with TARGETING_KEY_MISSING,
    # unless its split is certain without one: variant weights that give
    # one value all 10,000 (and no percentage short of 10,000, and no
    # segments) serve that value to every unit, so a context without a key
    # gets it too (SPLIT, "variants"), recording no exposure. A
    # stored value or shape the flag can't take fails only this flag (its
    # fail value, PARSE_ERROR), reported once. A kill switch served false
    # reads as KILL_SWITCH.
    #
    # When the unit's membership lookup fails, steps 1 and 2 are skipped and
    # the rest still decide, marked ERROR / GENERAL with the deciding step's
    # rule_id (none for the code default). The failure is memoised for the
    # unit of work and reported once, so it costs one failed query.
    class Resolver
      # A stored rule this flag can't serve. Internal; reported as RuleInvalid.
      class Invalid < StandardError; end
      # The unit's exposure couldn't be read (already reported). Internal.
      class ExposureLookupFailed < StandardError; end

      def call(request)
        static = request.registry.static_rule(request.definition.key)
        return Decision.new(request, static.rule, RuleSnapshot.empty).call if static && !Runtime.enabled?
        return unless Runtime.enabled?

        snapshot = Runtime.snapshot
        stored = snapshot.rule(request.definition.key) if snapshot.loaded
        rule = static ? static.pick(stored) : stored
        return unless rule

        Runtime.tracker.track(rule.key) if rule.equal?(stored) && !EvaluationTracker.untracked?
        Decision.new(request, rule, snapshot).call
      rescue Invalid => e
        invalid(request.definition, e)
      rescue ExposureLookupFailed
        definition = request.definition
        Evaluation.build(definition, definition.fail_value, reason: Reason::ERROR, error_code: ErrorCode::GENERAL)
      end

      private

      def invalid(definition, error)
        Reporting.once(:rule_invalid, definition.key, error.message) do
          Reporting.instrument(:rule_invalid, key: definition.key, error: error.message)
          Reporting.report(RuleInvalid.new("runtime rule for :#{definition.key} #{error.message}"), flag: definition.key.to_s)
        end
        Evaluation.build(definition, definition.fail_value, reason: Reason::ERROR, error_code: ErrorCode::PARSE_ERROR)
      end

      # One evaluation of one rule.
      class Decision
        attr_reader :definition, :context, :rule, :snapshot

        def initialize(request, rule, snapshot)
          @request = request
          @definition = request.definition
          @context = request.context
          @rule = rule
          @snapshot = snapshot
        end

        def call
          if rule.stopped? then serve(rule.stop_value, "stop_value", Reason::STATIC, "stopped")
          elsif rule.running? then running
          elsif !rule.draft? && !rule.paused? then raise Invalid, "has unknown status #{rule.status.inspect}"
          end
        end

        private

        def running
          key = unit_key
          return missing_unit if key.nil? && rule.needs_unit?

          members = key ? memberships(key) : []
          return without_members(key) if members.equal?(LOOKUP_FAILED)

          direct(members) || cohorts(members) || targeting(key)
        end

        def targeting(key)
          segments || (client_conditions_met? && split(key)) || fallthrough
        end

        def without_members(key)
          decided = targeting(key)
          value = decided ? decided.value : @request.code_default
          Evaluation.build(definition, value, reason: Reason::ERROR, error_code: ErrorCode::GENERAL, rule_id: decided&.rule_id)
        end

        def unit_key
          Runtime.unit_key(@request.registry, definition, context)
        end

        # Skipped entirely when no direct member or attached cohort member
        # could match.
        def memberships(key)
          return [] unless rule.members? || attached_cohorts.any? { |cohort, _| cohort.member_count.positive? }

          found = Runtime.memberships(definition.unit, key)
          return found if found.equal?(LOOKUP_FAILED)

          now = Time.now
          found.select { |membership| membership.live?(now) }
        end

        def direct(members)
          values = members.select { |m| m.rule_id == rule.id }.map { |m| cast(m.value, "a membership value") }
          return if values.empty?

          denied = values.include?(definition.off_value)
          build(denied ? definition.off_value : values.first, Reason::TARGETING_MATCH, denied ? "deny" : "allow")
        end

        def cohorts(members)
          ids = members.filter_map(&:cohort_id)
          matched = attached_cohorts.filter_map do |cohort, value|
            [ cohort.key, cast(value, "cohort #{cohort.key}'s value") ] if ids.include?(cohort.id)
          end
          return if matched.empty?

          key, value = matched.find { |_, served| served == definition.off_value } || matched.first
          build(value, Reason::TARGETING_MATCH, "cohort:#{key}")
        end

        # [[Cohort, stored value], ...] for live cohorts of this flag's unit.
        def attached_cohorts
          @attached_cohorts ||= rule.cohort_attachments.filter_map do |key, value|
            cohort = snapshot.cohort(key)
            [ cohort, value ] if cohort && !cohort.archived? && cohort.unit == definition.unit
          end
        end

        # Skipped for an anonymous (pre-authentication) context: the app's
        # resolver may read whoever is signed in.
        def segments
          resolver = StandardFlags.config.segment_resolver
          return if resolver.nil? || context.anonymous?

          rule.segments.each do |segment|
            name = segment["name"].to_s
            return serve(segment["value"], "segment #{name}'s value", Reason::TARGETING_MATCH, "segment:#{name}") if resolver.call(name, context)
          end
          nil
        end

        # A client with no platform skips per-platform ranges (as 0.2.2 did);
        # one whose platform is unknown meets no platform-scoped condition.
        def client_conditions_met?
          platforms = rule.platforms
          versions = rule.versions
          builds = rule.builds
          return true if platforms.empty? && versions.empty? && builds.empty?

          client = context.client
          return false if client.unknown_platform?

          platform = client.platform
          return false if platforms.any? && !platforms.include?(platform)
          return true if platform.nil?

          in_range?(VersionRange, versions[platform], client[:version]) && in_range?(BuildRange, builds[platform], client[:build])
        end

        # A missing range is met; a client value that's missing (or didn't
        # parse) meets no range; a stored range that doesn't parse fails the
        # flag.
        def in_range?(kind, stored, value)
          return true if stored.nil?

          range = kind.parse(stored.to_s)
          raise Invalid, "has an invalid #{kind == BuildRange ? 'build' : 'version'} range #{stored.inspect}" unless range

          range.satisfied_by?(value)
        end

        def split(key)
          bps = rule.percentage_bps
          return if bps.nil? && rule.weights.empty?
          raise Invalid, "has percentage_bps #{bps.inspect} outside 0..10000" if bps && !(0..Bucket::BUCKETS).cover?(bps)
          # Version 1 hashes both decisions the same way, so the variant
          # pick would only see buckets below the percentage.
          raise Invalid, "has both percentage_bps and variant weights under hash_version 1" if bps && rule.weights.any? && rule.hash_version == 1

          exposed = sticky_exposure(key)
          return exposed if exposed

          if bps && bucket("rollout", key) >= bps
            # Outside the percentage: an experiment (sticky or not) records
            # nothing, since the unit isn't in it; a `log_exposure:` flag
            # records what it is served instead, once the evaluator knows.
            note_exposure(key, nil) unless definition.experiment?
            return
          end

          evaluation = rule.weights.any? ? variants(key) : serve(rule.rollout_value || default_rollout_value, "rollout_value", Reason::SPLIT, "percentage")
          note_exposure(key, Runtime.wire(evaluation.value))
          evaluation
        end

        # The unit's standing exposure on a sticky flag, served as the split
        # would have served it; nil when there is none (or the flag isn't
        # sticky, or nothing records exposures here).
        def sticky_exposure(key)
          return unless definition.sticky? && records_exposures?

          @request.trail&.ledger = [ rule.id, key ]
          found = Runtime.exposure(@request.registry, definition.unit, key, rule)
          raise ExposureLookupFailed if found.equal?(LOOKUP_FAILED)
          return unless found

          value = cast(found.value, "an exposure")
          note_exposure(key, found.value, existing: true)
          build(value, Reason::SPLIT, rule.weights.any? ? "variants" : "percentage")
        end

        # A stored rule of a flag that logs exposures, on a store that keeps
        # them. Static rules (no id) never do.
        def records_exposures?
          definition.logs_exposures? && !rule.id.nil? && Runtime.exposures?
        end

        def note_exposure(key, value, existing: false)
          trail = @request.trail
          return unless trail && records_exposures?

          trail.ledger = [ rule.id, key ]
          trail.candidate = Candidate.new(rule_id: rule.id, key: definition.key, epoch: rule.exposure_epoch, unit: definition.unit,
                                          unit_key: key, value: value, sticky: definition.sticky?, existing: existing)
        end

        # Booleans roll out to "on"; other kinds must name the value.
        def default_rollout_value
          definition.boolean? ? "on" : nil
        end

        def variants(key)
          value = Bucket.layout(bucket("variant", key), checked_weights, definition.allowed_values)
          build(value, Reason::SPLIT, "variants")
        end

        def checked_weights
          weights = rule.weights.to_h { |variant, weight| [ cast(variant, "variant weights"), weight ] }
          unless weights.values.all?(Integer) && weights.values.all? { |w| w >= 0 } && weights.values.sum == Bucket::BUCKETS
            raise Invalid, "has variant weights that don't sum to #{Bucket::BUCKETS}"
          end

          weights
        end

        # The value a split serves every unit, whatever its key: weights
        # that give one value all 10,000, with no percentage (or 10,000).
        # Not for a rule with segments: a segment would decide before the
        # split, and a keyless context can't be asked the same way.
        def certain_split
          bps = rule.percentage_bps
          return unless rule.weights.any? && (bps.nil? || (bps == Bucket::BUCKETS && rule.hash_version != 1))
          return unless rule.segments.empty? && client_conditions_met?

          value, = checked_weights.find { |_, weight| weight == Bucket::BUCKETS }
          build(value, Reason::SPLIT, "variants") unless value.nil?
        end

        def bucket(decision, key)
          case rule.hash_version
          when 1 then Bucket.v1(rule.salt, key)
          when 2 then Bucket.v2(decision, rule.salt, key)
          else raise Invalid, "has unknown hash_version #{rule.hash_version.inspect}"
          end
        end

        def fallthrough
          return if rule.fallthrough_value.nil?

          serve(rule.fallthrough_value, "fallthrough_value", Reason::TARGETING_MATCH, "fallthrough")
        end

        def missing_unit
          certain = certain_split
          return certain if certain

          Reporting.instrument(:targeting_key_missing, key: definition.key, unit: definition.unit)
          if rule.fallthrough_value
            value = cast(rule.fallthrough_value, "fallthrough_value")
            rule_id = "fallthrough"
          else
            value = @request.code_default
          end
          Evaluation.build(definition, value, reason: Reason::ERROR, error_code: ErrorCode::TARGETING_KEY_MISSING,
                                              rule_id: rule_id)
        end

        def serve(stored, field, reason, rule_id)
          build(cast(stored, field), reason, rule_id)
        end

        def build(value, reason, rule_id)
          reason = Reason::KILL_SWITCH if definition.kill_switch? && value == false
          Evaluation.build(definition, value, reason: reason, rule_id: rule_id)
        end

        def cast(stored, field)
          value = definition.value_from_wire(stored)
          raise Invalid, "has #{stored.inspect} in #{field}, not one of #{definition.allowed_values.map { |v| Runtime.wire(v) }.join('/')}" if value.equal?(Parser::INVALID)

          value
        end
      end
    end
  end
end
