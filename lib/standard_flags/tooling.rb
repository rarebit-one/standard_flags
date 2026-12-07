require "date"
require "json"
require "pathname"
require "active_support/core_ext/string/inflections"
require "standard_flags/tooling/changes"
require "standard_flags/tooling/manifest"
require "standard_flags/tooling/manifest_check"
require "standard_flags/tooling/kotlin"

module StandardFlags
  # The logic behind the rake tasks, kept out of the rake file so it can be
  # tested without booting an app.
  module Tooling
    # `flags:list`: every flag, its value here, and where the value came from.
    # A permanent flag shows `permanent` in the remove_by column. With
    # runtime rules on, a `rule` column shows each flag's rule status, and a
    # header line the snapshot's revision and age.
    #
    # With `environments:` (`flags:list ENVS=staging,production`, or
    # `ENVS=all`) it lists instead each flag's code default in every one of
    # those environments: `default:` per environment, or the off value
    # marked `(forbidden)` where `forbidden_in:` forces it. Per-platform
    # defaults follow in brackets (`false (ios: true)`), and a static rule
    # (which is code) replaces the default with what it serves everyone,
    # marked `(static rule)`, or `(static rule, targeted)` when it serves
    # different units differently. ENV pins and stored runtime rules belong
    # to one process, so they are left out.
    class List
      HEADERS = %w[key kind value reason env_var remove_by].freeze
      RUNTIME_HEADERS = (HEADERS + %w[rule]).freeze

      # Every environment the registry names (in `default:`,
      # `platform_default:` and `forbidden_in:`), and the current one, sorted.
      def self.environments(registry)
        named = registry.definitions.flat_map do |definition|
          declared = definition.declared_default
          per_platform = definition.platform_default.values.flat_map { |value| value.is_a?(Hash) ? value.keys : [] }
          (declared.is_a?(Hash) ? declared.keys : []) + per_platform + definition.forbidden_in
        end
        (named + [ registry.current_env ]).map(&:to_s).uniq.sort
      end

      def initialize(registry: StandardFlags.registry, environments: nil)
        @registry = registry
        @environments = environments == :all ? self.class.environments(registry) : environments&.map(&:to_s)
      end

      def headers
        return [ "key", "kind", *@environments, "remove_by" ] if @environments

        rule_column? ? RUNTIME_HEADERS : HEADERS
      end

      def rows
        return environment_rows if @environments

        rule_column = rule_column?
        @registry.definitions.sort_by(&:key).map do |definition|
          evaluation = Evaluator.evaluate(@registry, definition.key, Context.empty)
          row = [ definition.key.to_s, definition.kind.to_s, evaluation.value.to_s, evaluation.reason,
                  evaluation.source_env_var || "-", lifecycle(definition) ]
          rule_column ? row << rule_cell(definition.key) : row
        end
      end

      def render
        table = [ headers ] + rows
        widths = headers.each_index.map { |i| table.map { |row| row[i].length }.max }
        lines = table.map { |row| row.each_with_index.map { |cell, i| cell.ljust(widths[i]) }.join("  ").rstrip }
        ([ (runtime_line unless @environments) ].compact + lines).join("\n")
      end

      private

      def environment_rows
        @registry.definitions.sort_by(&:key).map do |definition|
          [ definition.key.to_s, definition.kind.to_s, *@environments.map { |env| code_value(definition, env) }, lifecycle(definition) ]
        end
      end

      # With runtime rules on, or any static rule: the status of the rule
      # that decides, marked `(static)` when it is a static rule.
      def rule_column?
        Runtime.enabled? || !@registry.static_rules.empty?
      end

      def rule_cell(key)
        rule = Runtime.effective_rule(@registry, key)
        return "-" unless rule

        rule.equal?(@registry.static_rule(key)&.rule) ? "#{rule.status} (static)" : rule.status
      end

      def code_value(definition, env)
        return "#{definition.off_value} (forbidden)" if definition.forbidden_in?(env)

        static = @registry.static_rule(definition.key)
        return static_value(definition, static.rule, env) if static

        value = definition.default_for(env).to_s
        platforms = definition.platform_default.keys.sort.filter_map do |platform|
          own = definition.default_for(env, platform).to_s
          "#{platform}: #{own}" unless own == value
        end
        platforms.empty? ? value : "#{value} (#{platforms.join(', ')})"
      end

      # What a static rule serves everyone, when it serves everyone one value.
      def static_value(definition, rule, env)
        served = rule.stopped? ? rule.stop_value : rule.fallthrough_value
        everyone = rule.stopped? || (!rule.needs_unit? && rule.platforms.empty? && rule.versions.empty? && rule.builds.empty?)
        return "#{definition.default_for(env)} (static rule, targeted)" unless everyone && served

        "#{definition.value_from_wire(served)} (static rule)"
      end

      def lifecycle(definition)
        return "permanent" if definition.permanent?

        definition.remove_by&.iso8601 || "-"
      end

      def runtime_line
        return unless Runtime.enabled?

        snapshot = Runtime.snapshot
        return "runtime rules: not loaded (serving code defaults)" unless snapshot.loaded

        orphans = snapshot.rules.keys.reject { |key| @registry.key?(key) }
        line = "runtime rules: revision #{snapshot.revision}, #{snapshot.age}s old#{', stale' if snapshot.stale}"
        orphans.empty? ? line : "#{line}; rules for undeclared keys: #{orphans.sort.join(', ')}"
      end
    end

    # `flags:stale`: flags and modes past their remove_by date. Each one's
    # `final:` value says which branch to keep when deleting it. Permanent
    # flags have no remove_by date, so they never appear. Tombstones whose
    # `serve:` block is past its `until:` date are listed too: their static
    # wires are no longer served, so the block can be deleted.
    #
    # With runtime rules on it also lists rules worth cleaning up: at 100%
    # or stopped for 30 days or more, not evaluated in 14 days (when
    # `config.track_evaluations` is on), and rules for undeclared or
    # tombstoned keys; and memberships past `config.membership_retention`
    # that `flags:purge` would delete.
    #
    # With `config.track_compat` on, it says a compat window "can be
    # removed" only when tracking has run for at least 14 days (the flag's
    # tracking marker), a write has succeeded in the last 2 days (the
    # marker's last flush, so missing hits really mean no use), no hit has
    # landed in the last 14 days, and the window has passed on every
    # platform `until_clients:` names. A platform's window has passed when
    # every client declared for it enforces a minimum at or above the listed
    # version today (UTC), or when no client below that version has used
    # the flag (no hits from the platform, or its oldest version seen is at
    # or above it). Until tracking is old enough it says "not enough data";
    # when writes have stopped succeeding, "tracking unhealthy since …".
    class Stale
      SETTLED_AFTER = 30 * 86_400
      UNUSED_AFTER = 14 * 86_400

      def initialize(registry: StandardFlags.registry, today: Date.today, now: Time.now.utc, store: nil)
        @registry = registry
        @today = today
        @now = now
        @store = store
      end

      def definitions
        @registry.definitions.select { |definition| definition.stale?(@today) }.sort_by(&:remove_by)
      end

      # Tombstones whose static wires stopped being served after `until:`.
      def expired_serves
        @registry.tombstones.values.select { |tombstone| tombstone.serve_expired?(@today) }.sort_by(&:key)
      end

      def render
        stale = definitions
        lines =
          if stale.empty?
            [ "No flags are past their remove_by date." ]
          else
            stale.map do |definition|
              final = definition.final.nil? ? "" : ", final: #{definition.final.inspect}"
              "#{definition.key} (#{definition.kind}, owner: #{definition.owner}) " \
                "was due for removal on #{definition.remove_by.iso8601}#{final}"
            end
          end
        lines.concat(serve_lines)
        lines.concat(compat_lines)
        lines.concat(runtime_lines) if Runtime.enabled?
        lines.join("\n")
      end

      # Findings about stored rules and memberships, one String each.
      def runtime_findings
        loaded = store.load
        findings = loaded.rules.sort_by(&:key).flat_map { |rule| rule_findings(rule) }
        due = store.purgeable(before: @now - StandardFlags.config.membership_retention)
        unless (due[:removed] + due[:expired]).zero?
          findings << "#{due[:removed]} removed and #{due[:expired]} expired memberships are past retention; run flags:purge"
        end
        findings
      end

      private

      def store
        @store || Runtime.store
      end

      def serve_lines
        expired_serves.map do |tombstone|
          wires = tombstone.serve.flat_map { |audience, statics| statics.keys.map { |wire| "#{audience}.#{wire}" } }
          "tombstone #{tombstone.key} stopped serving #{wires.sort.join(', ')} after #{tombstone.serve_until.iso8601}; " \
            "its serve: block can be removed"
        end
      end

      def compat_lines
        windows = @registry.definitions.select(&:compat_window?).sort_by(&:key)
        return [] if windows.empty? || !StandardFlags.config.track_compat || !Runtime.enabled?

        stats = store.compat_stats(windows.map { |definition| definition.key.to_s })
        return [ "compat windows: the runtime store doesn't keep compat stats" ] if stats.nil?

        by_key = stats.group_by { |stat| stat.key.to_s }
        windows.filter_map { |definition| compat_finding(definition, by_key.fetch(definition.key.to_s, [])) }
      rescue StandardError => e
        [ "compat windows: could not read the stats (#{(e.cause_class if e.is_a?(Runtime::StoreError)) || e.class})" ]
      end

      def compat_finding(definition, stats)
        marker, stats = stats.partition(&:marker?)
        since = marker.first&.first_seen_at
        if since.nil? || since > @now - Runtime::CompatTracker::IDLE
          tracking = since ? "tracking since #{day(since)}" : "no tracking recorded yet"
          return "compat #{definition.key}: not enough data to judge its window (#{tracking}; needs 14 days)"
        end
        flushed = marker.first.last_flushed_at
        if flushed.nil? || flushed < @now - Runtime::CompatTracker::HEALTHY
          return "compat #{definition.key}: tracking unhealthy since #{day(flushed || since)} (no successful write since); " \
                 "not enough data to judge its window"
        end

        last = stats.filter_map(&:last_hit_at).max
        return if last && last > @now - Runtime::CompatTracker::IDLE
        return unless definition.until_clients.all? { |platform, cutoff| window_passed?(platform, cutoff, stats) }

        windows = definition.until_clients.map { |platform, cutoff| "#{platform} #{cutoff}" }.join(", ")
        seen = last ? "no hits since #{day(last)}" : "no hits since tracking began on #{day(since)}"
        "compat #{definition.key} (owner: #{definition.owner}) is past its window on every platform (#{windows}) " \
          "and has had #{seen}; it can be removed"
      end

      def window_passed?(platform, cutoff, stats)
        apps = @registry.clients.each_value.select { |app| app.platform == platform }
        return true if !apps.empty? && apps.all? { |app| enforced_at_least?(app, cutoff) }

        stat = stats.find { |entry| entry.platform == platform }
        return true if stat.nil?

        oldest = Version.parse(stat.oldest_version)
        !oldest.nil? && oldest >= cutoff
      end

      def enforced_at_least?(app, cutoff)
        policy = app.resolve
        return false if policy.min_version.nil? || @now.utc.to_date < policy.enforce_on

        ceiling = policy.ceiling
        minimum = ceiling ? [ policy.min_version, ceiling ].min : policy.min_version
        minimum >= cutoff
      end

      def runtime_lines
        findings = runtime_findings
        findings.empty? ? [ "No stale runtime rules." ] : findings
      rescue StandardError => e
        [ "runtime rules: could not read the store (#{(e.cause_class if e.is_a?(Runtime::StoreError)) || e.class})" ]
      end

      def rule_findings(rule)
        findings = []
        if (reason = Runtime.dropped_reason(rule.key))
          findings << "rule :#{rule.key} is dropped at load by config.rule_filter (#{reason}); fix the rule or the filter"
        end
        if @registry.tombstoned?(rule.key)
          findings << "rule :#{rule.key} is for a tombstoned flag"
        elsif !@registry.key?(rule.key)
          findings << "rule :#{rule.key} is for an undeclared flag"
        end
        if v1_split?(rule)
          findings << "rule :#{rule.key} is hash version 1 with a percentage and variant weights; its flag fails with " \
                      "PARSE_ERROR (Pause, SetVariants with {}, Ramp with value:, then Start)"
        end
        if rule.percentage_bps == Bucket::BUCKETS && rule.full_since && rule.full_since <= @now - SETTLED_AFTER
          findings << "rule :#{rule.key} has served 100% since #{day(rule.full_since)}; remove the flag or Stop it"
        end
        if rule.stopped? && rule.updated_at && rule.updated_at <= @now - SETTLED_AFTER
          findings << "rule :#{rule.key} has been stopped since #{day(rule.updated_at)}; remove the flag"
        end
        last = rule.last_evaluated_at || rule.updated_at
        if StandardFlags.config.track_evaluations && last && last <= @now - UNUSED_AFTER
          seen = rule.last_evaluated_at ? "since #{day(last)}" : "since it changed on #{day(last)}"
          findings << "rule :#{rule.key} has not been evaluated #{seen}"
        end
        findings
      end

      def day(time)
        time.utc.to_date.iso8601
      end

      # A stored version 1 rule with both a percentage and weights, which the
      # read path refuses (see Validation.v1_split!).
      def v1_split?(rule)
        rule.hash_version == 1 && !rule.percentage_bps.nil? && rule.weights.any?
      rescue Runtime::Resolver::Invalid
        false
      end
    end

    # `flags:refs`: fails on keys read in code but not declared (including
    # tombstoned ones), and warns on declared flags nothing reads.
    class Refs
      CALL = /\b(?:on\?|off\?|mode|variant|evaluate|peek|sensor|enabled\?)\(\s*[:"']([a-z][a-z0-9_]*)/
      GUARD = /\brequires_flag[\s(]+[:"']([a-z][a-z0-9_]*)/
      PATTERNS = [ CALL, GUARD ].freeze

      Result = Data.define(:references, :undeclared, :unreferenced) do
        def failed?
          !undeclared.empty?
        end
      end

      def initialize(registry: StandardFlags.registry, root: Dir.pwd, paths: nil, extensions: nil, exclude: nil)
        config = StandardFlags.config
        @registry = registry
        @root = Pathname(root)
        @paths = paths || config.refs_paths
        @extensions = extensions || config.refs_extensions
        @exclude = Array(exclude || config.registry_path).map { |path| @root.join(path).expand_path.to_s }
      end

      def call
        references = Hash.new { |hash, key| hash[key] = [] }
        files.each do |file|
          File.foreach(file).with_index(1) do |line, number|
            PATTERNS.each do |pattern|
              line.scan(pattern) { |(key)| references[key.to_sym] << "#{relative(file)}:#{number}" }
            end
          end
        end

        Result.new(
          references: references.to_h,
          undeclared: references.keys.reject { |key| @registry.key?(key) }.sort.to_h { |key| [ key, references[key] ] },
          unreferenced: (@registry.keys - references.keys).sort
        )
      end

      def render(result)
        lines = result.undeclared.map do |key, locations|
          label = @registry.tombstoned?(key) ? "tombstoned" : "undeclared"
          "ERROR #{label} flag :#{key} used at #{locations.join(', ')}"
        end
        lines += result.unreferenced.map { |key| "WARN  declared flag :#{key} has no references" }
        lines << "flags:refs OK (#{result.references.size} keys referenced)" if lines.empty?
        lines.join("\n")
      end

      private

      def files
        glob = "**/*.{#{@extensions.join(',')}}"
        @paths.flat_map { |path| Dir.glob(@root.join(path, glob).to_s) }
              .map { |file| File.expand_path(file) }
              .uniq.sort - @exclude
      end

      def relative(file)
        Pathname(file).relative_path_from(@root.expand_path).to_s
      end
    end

    # `standard_flags:typescript`: a `.d.ts` with one Features interface per
    # audience, keyed by wire name; one `<Audience>Wire` union per audience
    # (every wire it is told, deprecated static wires included, as in the
    # manifest); every flag key and its stored values; the OFREP request and
    # response shapes of StandardFlags::OFREP::Controller; and the shapes of
    # StandardFlags::MCP's results, which the admin pages
    # (`standard_flags:admin`) are typed from.
    class TypeScript
      IDENTIFIER = /\A[A-Za-z_$][A-Za-z0-9_$]*\z/

      # What the OFREP endpoint (StandardFlags::OFREP::Controller) and
      # `payload(format: :ofrep)` send. Static apart from the wire unions
      # each response is parameterised with.
      OFREP_TYPES = <<~TS.freeze
        // OFREP requests and responses (StandardFlags::OFREP::Controller).
        export type OfrepReason = #{(Reason::ALL - [ Reason::ERROR ]).map(&:to_json).join(' | ')};
        export type OfrepErrorCode = #{Delivery::ERROR_CODES.map(&:to_json).join(' | ')};

        // Other context fields are ignored by the server; a header wins over the body.
        export interface OfrepEvaluationRequest {
          readonly context: {
            readonly targetingKey?: string;
            readonly platform?: string;
            readonly appVersion?: string;
            readonly app_version?: string;
            readonly build?: string | number;
            readonly [field: string]: unknown;
          };
        }

        export interface OfrepEvaluationSuccess<W extends string = string> {
          readonly key: W;
          readonly value: boolean | string;
          readonly reason: OfrepReason;
          readonly variant: string;
        }

        export interface OfrepEvaluationFailure<W extends string = string> {
          readonly key: W;
          readonly errorCode: OfrepErrorCode;
          readonly errorDetails: string;
        }

        export type OfrepEvaluation<W extends string = string> = OfrepEvaluationSuccess<W> | OfrepEvaluationFailure<W>;

        export interface OfrepBulkResponse<W extends string = string> {
          readonly flags: ReadonlyArray<OfrepEvaluation<W>>;
          readonly metadata: { readonly version: string };
        }

        // The single-flag 404. FLAG_NOT_FOUND never appears in a bulk entry.
        export interface OfrepFlagNotFound {
          readonly key: string;
          readonly errorCode: "FLAG_NOT_FOUND";
          readonly errorDetails: string;
        }

        export interface OfrepInvalidContext {
          readonly key?: string;
          readonly errorCode: "INVALID_CONTEXT";
          readonly errorDetails: string;
        }

        export type OfrepBulkResponseByAudience = {
          readonly [A in keyof WiresByAudience]: OfrepBulkResponse<WiresByAudience[A]>;
        };
      TS

      # The JSON StandardFlags::MCP returns (and the admin controller passes
      # as props). Static: the flag-specific parts are FlagKey and FlagValues.
      MCP_TYPES = <<~TS.freeze
        // Results of StandardFlags::MCP tools: the admin page props.
        export type FlagKind = "flag" | "kill_switch" | "mode" | "experiment" | "compat";
        export type RuleStatus = "draft" | "running" | "paused" | "stopped";

        export interface FlagPin {
          readonly env_var: string;
          readonly label: string;
        }

        export interface FlagRuleSummary {
          readonly status: RuleStatus;
          readonly revision: number;
          readonly percentage_bps: number | null;
          readonly member_count: number;
          /** Why config.rule_filter dropped the stored rule at load, or null. */
          readonly dropped: string | null;
        }

        export interface FlagRule {
          readonly status: RuleStatus;
          readonly revision: number;
          readonly hash_version: number;
          readonly percentage_bps: number | null;
          readonly rollout_value: string | null;
          readonly variant_weights: Readonly<Record<string, number>>;
          readonly fallthrough_value: string | null;
          readonly stop_value: string | null;
          readonly conditions: Readonly<Record<string, unknown>>;
          readonly cohorts: ReadonlyArray<{ readonly cohort: string; readonly value: string }>;
          readonly hidden_cohorts: number;
          readonly member_count: number;
          readonly full_since: string | null;
          readonly last_evaluated_at: string | null;
          /** The exposure epoch (a fresh restart moves it on). */
          readonly exposure_epoch: number;
          readonly description: string | null;
          /** Why config.rule_filter dropped the stored rule at load, or null. */
          readonly dropped: string | null;
        }

        export interface FlagSummary {
          readonly key: FlagKey;
          readonly kind: FlagKind;
          readonly owner: string | null;
          readonly description: string | null;
          readonly unit: string | null;
          readonly values: ReadonlyArray<string>;
          readonly value: string | null;
          readonly reason: string;
          readonly source: string;
          readonly pinned: FlagPin | null;
          /** The flag's static rule (declared in code), or null. */
          readonly static: FlagStaticRule | null;
          readonly rule: FlagRuleSummary | null;
        }

        export interface FlagStaticRule {
          readonly status: RuleStatus;
          readonly precedence: "over" | "under";
          /** Whether it decides now (with precedence under, a running or stopped stored rule decides). */
          readonly serving: boolean;
        }

        export interface FlagList {
          readonly flags: ReadonlyArray<FlagSummary>;
          readonly runtime_rules: boolean;
          readonly store_revision: number | null;
        }

        export interface FlagEvaluation {
          readonly unit_key: string | null;
          readonly value: string | null;
          readonly variant: string | null;
          readonly reason: string;
          readonly error_code: string | null;
          readonly rule_id: string | null;
          readonly source: string;
        }

        export interface FlagDetail {
          readonly key: FlagKey;
          readonly kind: FlagKind;
          readonly owner: string | null;
          readonly description: string | null;
          readonly unit: string | null;
          readonly values: ReadonlyArray<string>;
          readonly default: string | null;
          readonly evaluation: FlagEvaluation;
          readonly pinned: FlagPin | null;
          readonly static: FlagStaticRule | null;
          readonly runtime_rules: boolean;
          readonly rule: FlagRule | null;
          readonly store_revision: number | null;
        }

        export interface FlagMember {
          readonly unit: string;
          readonly unit_key: string;
          readonly value: string;
          readonly expires_at: string | null;
          readonly expired: boolean;
          readonly added_at: string | null;
        }

        export interface FlagMemberPage {
          readonly total: number;
          readonly offset: number;
          readonly limit: number;
          readonly next_offset: number | null;
          readonly revealed: boolean;
          readonly members: ReadonlyArray<FlagMember>;
        }

        /**
         * "unknown_weights": what served the period isn't known (weights set before the
         * history was kept, or a store without it). "untestable": a sticky: false flag
         * whose weights changed this epoch. "suppressed": a status the counts alone
         * give (thin, or a weight-0 variant exposed) while a cell is suppressed.
         */
        export type SrmStatus = "ok" | "mismatch" | "thin" | "unknown_weights" | "untestable" | "suppressed";

        /** Counts as config.count_filter shows them: null is a suppressed cell. */
        export type ExposureCounts = Readonly<Record<string, number | null>>;

        export interface ExperimentWeightPeriod {
          /** null for weights set before the history was kept. */
          readonly since: string | null;
          readonly weights: Readonly<Record<string, number>>;
          readonly known: boolean;
        }

        export interface ExperimentStatus {
          readonly key: FlagKey;
          readonly kind: FlagKind;
          readonly sticky: boolean;
          readonly unit: string | null;
          readonly values: ReadonlyArray<string>;
          readonly rule: FlagRule | null;
          readonly epoch: number | null;
          readonly description?: string | null;
          readonly weights?: Readonly<Record<string, number>>;
          readonly weight_history?: ReadonlyArray<ExperimentWeightPeriod>;
          readonly counts: ExposureCounts;
          /** True when any cell was suppressed or changed; totals are then left out. */
          readonly suppressed: boolean;
          readonly total?: number;
          readonly srm: {
            readonly status: SrmStatus | null;
            readonly periods: number;
            readonly minimum: number;
            readonly p: number | null;
            readonly note?: string;
          } | null;
          /** With detail: true. */
          readonly srm_detail?: ExperimentSrm;
        }

        export interface ExperimentSrmPeriod {
          readonly since: string | null;
          /** Units first seen from here count: a minute or so after since, while old rules still serve. */
          readonly counted_since: string | null;
          readonly until: string | null;
          readonly weights: Readonly<Record<string, number>>;
          readonly known: boolean;
          readonly counts: ExposureCounts;
          /** True when any cell on the surface was suppressed or changed. */
          readonly suppressed: boolean;
          readonly status: SrmStatus;
          /** null when the period wasn't tested. */
          readonly df: number | null;
          /** Left out when suppressed. */
          readonly total?: number;
          readonly chi2?: number | null;
          readonly p?: number | null;
          readonly expected?: Readonly<Record<string, number>>;
        }

        export interface ExperimentSrm {
          readonly key: FlagKey;
          readonly epoch: number;
          readonly status: SrmStatus | null;
          readonly alarm_p: number;
          readonly minimum: number;
          readonly periods: ReadonlyArray<ExperimentSrmPeriod>;
          /** Set when the store keeps no weight history. */
          readonly note?: string;
        }

        export interface FlagAuditEntry {
          readonly event: string;
          readonly occurred_at: string | null;
          readonly actor: string | null;
          readonly reason: string | null;
          readonly revision: number | null;
        }
      TS

      def initialize(registry: StandardFlags.registry)
        @registry = registry
      end

      def render
        audiences = @registry.audiences
        out = [ "// Generated by `bin/rails standard_flags:typescript`. Do not edit by hand.", "" ]
        audiences.each do |audience|
          out << "export interface #{interface_name(audience)} {"
          @registry.wires(audience).each do |wire, definition|
            out << "  readonly #{property(wire)}: #{type(definition)};"
          end
          out << "}" << ""
        end
        out << "export type FeaturesByAudience = {"
        audiences.each { |audience| out << "  #{property(audience.to_s)}: #{interface_name(audience)};" }
        out << "};" << ""
        out.concat(wire_types)
        out.concat(flag_types)
        out << OFREP_TYPES
        out << MCP_TYPES
        out.join("\n")
      end

      private

      # `<Audience>Wire` per manifest audience, and WiresByAudience.
      def wire_types
        manifest = Manifest.new(registry: @registry).to_h
        wires = Manifest.wires_in(manifest)
        names = manifest.fetch("audiences").keys.sort
        out = names.map do |audience|
          list = wires.fetch(audience, {}).keys.sort.map(&:to_json)
          "export type #{wire_type_name(audience)} = #{list.empty? ? 'never' : list.join(' | ')};"
        end
        out << "" << "// Every audience the manifest lists, so it may name audiences FeaturesByAudience doesn't."
        out << "export type WiresByAudience = {"
        names.each { |audience| out << "  readonly #{property(audience)}: #{wire_type_name(audience)};" }
        out << "};" << ""
      end

      def wire_type_name(audience)
        "#{audience.to_s.camelize}Wire"
      end

      # FlagKey (every declared key) and FlagValues (each flag's stored
      # values: "on"/"off", mode values, variants).
      def flag_types
        definitions = @registry.definitions.sort_by(&:key)
        keys = definitions.map { |definition| definition.key.to_s.to_json }
        out = [ "export type FlagKey = #{keys.empty? ? 'never' : keys.join(' | ')};", "", "export type FlagValues = {" ]
        definitions.each do |definition|
          values = definition.allowed_values.map { |value| Runtime.wire(value).to_json }.join(" | ")
          out << "  readonly #{property(definition.key.to_s)}: #{values};"
        end
        out << "};" << ""
      end

      def interface_name(audience)
        "#{audience.to_s.camelize}Features"
      end

      def property(name)
        name.match?(IDENTIFIER) ? name : name.to_json
      end

      def type(definition)
        return "boolean" if definition.boolean?

        definition.allowed_values.map { |value| value.to_s.to_json }.join(" | ")
      end
    end
  end
end
