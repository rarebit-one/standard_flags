require "digest"

module StandardFlags
  # Deterministic bucketing into 10,000 basis points. These functions are a
  # permanent contract: changing them would move every unit to a new bucket.
  # A new algorithm gets a new version; old flags keep theirs. The shared
  # conformance fixtures pin test vectors for every version.
  module Bucket
    BUCKETS = 10_000
    VERSIONS = [ 1, 2 ].freeze
    DECISIONS = %w[rollout variant].freeze
    COLUMN_FORMAT = /\A[a-zA-Z_][a-zA-Z0-9_]*(\.[a-zA-Z_][a-zA-Z0-9_]*)?\z/
    # The characters Ruby's String#strip removes (Postgres text can't hold
    # the NUL it also removes), so a key Ruby treats as blank is NULL in SQL.
    SQL_WHITESPACE = "' ' || chr(9) || chr(10) || chr(11) || chr(12) || chr(13)".freeze

    module_function

    # Version 1: SHA-256 of "salt:unit_key", first 15 hex digits, mod 10,000.
    # One input per unit: the rollout check and the variant choice read the
    # same bucket, so a version 1 rule has a percentage or variant weights,
    # never both.
    def v1(salt, unit_key)
      return nil if blank?(unit_key)

      bucket("#{salt}:#{unit_key}")
    end

    # Version 2, the default for new flags. The rollout check and the variant
    # choice hash different inputs, and the delimiters are explicit so two
    # different (salt, unit) pairs can never produce the same input.
    def v2(decision, salt, unit_key)
      decision = check_decision!(decision)
      return nil if blank?(unit_key)

      bucket("v2|#{decision}|#{salt}|#{unit_key}")
    end

    # The Postgres twin of `v1`, so counting rows and serving agree. Bind the
    # salt with `sanitize_sql([sql, salt: salt])`. A NULL or blank column
    # yields NULL, matching `v1`'s nil, never a random bucket.
    def sql_v1(column:)
      sql_hash(":salt || ':' || #{sql_unit(column)}")
    end

    # The Postgres twin of `v2`. Bind the salt as for `sql_v1`.
    def sql_v2(column:, decision: "rollout")
      decision = check_decision!(decision)
      sql_hash("'v2|#{decision}|' || :salt || '|' || #{sql_unit(column)}")
    end

    # The Postgres twin of `version`: `sql_v1` or `sql_v2`. Version 1 has one
    # input for both decisions, so `decision:` only has to be a known one.
    def sql(version:, column:, decision: "rollout")
      case check_version!(version)
      when 1
        check_decision!(decision)
        sql_v1(column: column)
      when 2 then sql_v2(column: column, decision: decision)
      end
    end

    # A WHERE fragment that holds for rows whose bucket is below `:bps`, the
    # same test a percentage rule makes, so a count of eligible rows and the
    # units served can't disagree. Bind `:salt` and `:bps`:
    #
    #   Device.where(Bucket.sql_predicate(version: 2, column: "devices.id"), salt: salt, bps: 500)
    #
    # A NULL or blank column has no bucket, so it never matches.
    def sql_predicate(version:, column:, decision: "rollout")
      "(#{sql(version: version, column: column, decision: decision)}) < :bps"
    end

    # The value whose range holds `bucket` when `weights` (`{ value =>
    # basis points }`, summing to 10,000) are laid out in `order`: the first
    # value takes [0, w1), the next [w1, w1 + w2), and so on. A value missing
    # from `weights` weighs 0. Pure: no hashing, no rule. A nil bucket (no
    # unit key) has no value.
    def layout(bucket, weights, order)
      return nil if bucket.nil?
      raise ArgumentError, "bucket must be an Integer from 0 to #{BUCKETS - 1}" unless bucket.is_a?(Integer) && (0...BUCKETS).cover?(bucket)

      check_weights!(weights, order)
      upper = 0
      order.find { |value| bucket < (upper += weights.fetch(value, 0)) }
    end

    def bucket(input)
      Digest::SHA256.hexdigest(input)[0, 15].to_i(16) % BUCKETS
    end

    def check_decision!(decision)
      decision = decision.to_s
      raise ArgumentError, "decision must be one of #{DECISIONS.inspect}" unless DECISIONS.include?(decision)

      decision
    end

    def check_version!(version)
      raise ArgumentError, "version must be one of #{VERSIONS.inspect}" unless VERSIONS.include?(version)

      version
    end

    def check_weights!(weights, order)
      raise ArgumentError, "order must list each value once" unless order.is_a?(Array) && order.uniq.size == order.size
      raise ArgumentError, "weights must be a Hash of value => Integer" unless weights.is_a?(Hash)

      unknown = weights.keys - order
      raise ArgumentError, "weights name values not in order: #{unknown.inspect}" unless unknown.empty?
      raise ArgumentError, "weights must be Integers of 0 or more" unless weights.values.all? { |w| w.is_a?(Integer) && w >= 0 }
      raise ArgumentError, "weights must sum to #{BUCKETS}, not #{weights.values.sum}" unless weights.values.sum == BUCKETS
    end

    def sql_hash(input)
      "('x' || substr(encode(sha256(convert_to(#{input}, 'UTF8')), 'hex'), 1, 15))::bit(60)::bigint % #{BUCKETS}"
    end

    def sql_unit(column)
      raise ArgumentError, "column #{column.inspect} is not a plain identifier" unless column.to_s.match?(COLUMN_FORMAT)

      "(CASE WHEN btrim(#{column}::text, #{SQL_WHITESPACE}) = '' THEN NULL ELSE #{column}::text END)"
    end

    def blank?(unit_key)
      unit_key.nil? || unit_key.to_s.strip.empty?
    end
  end
end
