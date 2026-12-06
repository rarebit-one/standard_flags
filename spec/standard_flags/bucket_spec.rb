require "spec_helper"

# Fixed vectors live in conformance/bucket_vectors.json.
RSpec.describe StandardFlags::Bucket do
  it "implements v1 as SHA-256 of salt:unit_key" do
    expected = Digest::SHA256.hexdigest("new_checkout:acct_42")[0, 15].to_i(16) % 10_000
    expect(described_class.v1("new_checkout", "acct_42")).to eq(expected)
  end

  it "hashes rollout and variant decisions separately in v2" do
    rollout = described_class.v2(:rollout, "salt", "acct_42")
    variant = described_class.v2("variant", "salt", "acct_42")
    expect(rollout).to eq(Digest::SHA256.hexdigest("v2|rollout|salt|acct_42")[0, 15].to_i(16) % 10_000)
    expect(variant).not_to eq(rollout)
  end

  it "stays within 0...10_000" do
    buckets = (1..500).map { |i| described_class.v2(:rollout, "salt", "acct_#{i}") }
    expect(buckets).to all(be_between(0, 9_999))
  end

  it "returns nil for a missing unit key instead of a random bucket" do
    expect([ described_class.v1("s", nil), described_class.v2(:rollout, "s", ""), described_class.v2(:variant, "s", " ") ])
      .to eq([ nil, nil, nil ])
  end

  it "rejects unknown decisions" do
    expect { described_class.v2(:ramp, "s", "u") }.to raise_error(ArgumentError, /decision/)
    expect { described_class.sql_v2(column: "id", decision: "ramp") }.to raise_error(ArgumentError)
  end

  describe ".sql_v2" do
    it "builds the Postgres twin with a bound salt" do
      sql = described_class.sql_v2(column: "devices.id")
      expect(sql).to start_with("('x' || substr(encode(sha256(convert_to('v2|rollout|' || :salt || '|' || ")
      expect(sql).to include("devices.id::text").and(end_with("::bit(60)::bigint % 10000"))
    end

    it "maps a blank column (any whitespace String#strip removes) to NULL like v2 maps it to nil" do
      expect(described_class.sql_v2(column: "id", decision: :variant))
        .to include("'v2|variant|'",
                    "CASE WHEN btrim(id::text, ' ' || chr(9) || chr(10) || chr(11) || chr(12) || chr(13)) = '' " \
                    "THEN NULL ELSE id::text END")
      expect([ "\t", "\n", "\v", "\f", "\r", " \r\n " ].map { |key| described_class.v2(:rollout, "s", key) }).to all(be_nil)
    end

    it "refuses anything but a plain column identifier" do
      expect { described_class.sql_v2(column: "id); DROP TABLE x; --") }.to raise_error(ArgumentError, /identifier/)
    end
  end

  describe ".sql_v1" do
    it "builds the Postgres twin of salt:unit_key with a bound salt and the same blank rule" do
      sql = described_class.sql_v1(column: "accounts.id")
      expect(sql).to start_with("('x' || substr(encode(sha256(convert_to(:salt || ':' || (CASE WHEN btrim(accounts.id::text, ")
      expect(sql).to end_with("::bit(60)::bigint % 10000")
      expect { described_class.sql_v1(column: "id; --") }.to raise_error(ArgumentError, /identifier/)
    end
  end

  describe ".sql and .sql_predicate" do
    it "picks the twin for a version" do
      expect(described_class.sql(version: 1, column: "id")).to eq(described_class.sql_v1(column: "id"))
      expect(described_class.sql(version: 1, column: "id", decision: :variant)).to eq(described_class.sql_v1(column: "id"))
      expect(described_class.sql(version: 2, column: "id", decision: :variant)).to eq(described_class.sql_v2(column: "id", decision: :variant))
    end

    it "compares the bucket with a bound :bps" do
      expect(described_class.sql_predicate(version: 2, column: "devices.id"))
        .to eq("(#{described_class.sql_v2(column: 'devices.id')}) < :bps")
      expect(described_class.sql_predicate(version: 1, column: "id")).to eq("(#{described_class.sql_v1(column: 'id')}) < :bps")
    end

    it "refuses an unknown version or decision" do
      expect { described_class.sql_predicate(version: 3, column: "id") }.to raise_error(ArgumentError, /version must be one of \[1, 2\]/)
      expect { described_class.sql_predicate(version: "1", column: "id") }.to raise_error(ArgumentError, /version/)
      expect { described_class.sql(version: 1, column: "id", decision: :ramp) }.to raise_error(ArgumentError, /decision/)
    end
  end

  describe ".layout" do
    let(:weights) { { "control" => 3_400, "savings" => 3_300, "privacy" => 3_300 } }
    let(:order) { %w[control savings privacy] }

    it "lays the weights out in order: [0, w1), [w1, w1 + w2), ..." do
      expect([ 0, 3_399, 3_400, 6_699, 6_700, 9_999 ].map { |bucket| described_class.layout(bucket, weights, order) })
        .to eq(%w[control control savings savings privacy privacy])
    end

    it "follows the order, not the Hash's, and gives a value weighing 0 (or missing) no range" do
      expect(described_class.layout(0, { "b" => 5_000, "a" => 5_000 }, %w[a b])).to eq("a")
      expect(described_class.layout(0, { "a" => 0, "b" => 10_000 }, %w[a b c])).to eq("b")
      expect(described_class.layout(9_999, { "a" => 10_000 }, %w[a b])).to eq("a")
    end

    it "has no value for a missing bucket" do
      expect(described_class.layout(nil, weights, order)).to be_nil
    end

    {
      "a bucket out of range" => [ 10_000, { "a" => 10_000 }, %w[a], /bucket/ ],
      "a non-Integer bucket" => [ 1.0, { "a" => 10_000 }, %w[a], /bucket/ ],
      "weights not summing to 10,000" => [ 1, { "a" => 9_000 }, %w[a], /sum to 10000, not 9000/ ],
      "a negative weight" => [ 1, { "a" => 11_000, "b" => -1_000 }, %w[a b], /0 or more/ ],
      "a value not in order" => [ 1, { "a" => 5_000, "z" => 5_000 }, %w[a], /not in order/ ],
      "a value listed twice in order" => [ 1, { "a" => 10_000 }, %w[a a], /once/ ],
      "weights that aren't a Hash" => [ 1, [ [ "a", 10_000 ] ], %w[a], /Hash/ ]
    }.each do |name, (bucket, given, sequence, message)|
      it "refuses #{name}" do
        expect { described_class.layout(bucket, given, sequence) }.to raise_error(ArgumentError, message)
      end
    end
  end
end
