require "spec_helper"
require "json_schemer"
require "standard_flags/open_feature"

# platform_default: (per-platform code defaults) and apply_at: (when a
# client applies a value), for client-exposed flags.
RSpec.describe StandardFlags::Definition, "#default_for" do
  def flag(**attributes)
    described_class.new(:flag, :home_tabs, { owner: "mobile", remove_by: "2027-01-01", final: true, expose: { mobile: :homeTabs } }.merge(attributes))
  end

  def client(platform)
    StandardFlags::Context.new(env: "production", client: { platform: platform, version: "2.0.0" })
  end

  describe "platform_default:" do
    let(:definition) do
      flag(default: { "staging" => true }, platform_default: { ios: true, android: { "staging" => false, "development" => true } })
    end

    it "picks the client's platform's default" do
      expect(definition.platform_default).to eq("ios" => true, "android" => { "staging" => false, "development" => true })
      expect(definition.default_for("production", "ios")).to be(true)
      expect(definition.default_for("staging", "android")).to be(false)
      expect(definition.default_for("development", "android")).to be(true)
    end

    it "falls back to default: for other platforms, no platform, and environments a platform doesn't list" do
      expect(definition.default_for("production", "android")).to be(false)
      expect(definition.default_for("staging", "web")).to be(true)
      expect(definition.default_for("staging")).to be(true)
    end

    it "casts mode values" do
      definition = described_class.new(:mode, :sync, owner: "m", preset: :sensor, expose: { mobile: :sync }, platform_default: { web: "on" })
      expect(definition.default_for("production", "web")).to eq(:on)
    end

    it "is refused when it can't apply" do
      expect { flag(platform_default: {}) }.to raise_error(StandardFlags::DefinitionError, /platform_default: must be a Hash of platform => value/)
      expect { flag(platform_default: { tv: true }) }.to raise_error(StandardFlags::DefinitionError, /platform :tv is not one of config.client_platforms/)
      expect { flag(platform_default: { ios: :maybe }) }.to raise_error(StandardFlags::DefinitionError, /platform_default: :maybe is not one of/)
      expect { flag(platform_default: { ios: {} }) }.to raise_error(StandardFlags::DefinitionError, /platform_default: for ios lists no environments/)
      expect { flag(expose: nil, platform_default: { ios: true }) }.to raise_error(StandardFlags::DefinitionError, /only applies to a flag with expose:/)
    end

    it "refuses the unknown platform, which no client ever reports as its platform" do
      StandardFlags.config.client_platforms = %w[ios android unknown]
      expect { flag(platform_default: { unknown: true }) }.to raise_error(StandardFlags::DefinitionError, /platform :unknown is not one of/)
    end

    it "is the default the get_flag tool reports for the tool's client" do
      define_flags do
        flag :home_tabs, owner: "mobile", remove_by: "2027-01-01", final: true, expose: { mobile: :homeTabs }, platform_default: { ios: true }
      end
      StandardFlags.config.authorize = ->(*) { true }
      actor = StandardFlags::Actor.system("spec")
      expect(StandardFlags::MCP.tool("get_flag", client: { platform: "ios", version: "2.0.0" }).call({ "key" => "home_tabs" }, actor: actor))
        .to include("default" => "on")
      expect(StandardFlags::MCP.tool("get_flag").call({ "key" => "home_tabs" }, actor: actor)).to include("default" => "off")
    end

    it "must keep a forbidden_in: flag off where it is forbidden" do
      expect { flag(forbidden_in: %w[production], platform_default: { ios: true }) }
        .to raise_error(StandardFlags::DefinitionError, /platform_default: defaults to true for ios in production, where it is forbidden_in:/)
      expect(flag(forbidden_in: %w[production], platform_default: { ios: { "staging" => true } }).default_for("staging", "ios")).to be(true)
    end

    it "is what a client on that platform evaluates to, and the guard still wins" do
      define_flags do
        flag :home_tabs, owner: "mobile", remove_by: "2027-01-01", final: true, expose: { mobile: :homeTabs },
                         forbidden_in: %w[production], platform_default: { ios: { "staging" => true } }
      end
      staging = StandardFlags::Context.new(env: "staging", client: { platform: "ios", version: "2.0.0" })
      expect(StandardFlags.evaluate(:home_tabs, for: staging)).to have_attributes(value: true, reason: "DEFAULT")
      expect(StandardFlags.evaluate(:home_tabs, for: client("ios"))).to have_attributes(value: false, reason: "DISABLED")
      expect(StandardFlags.payload(:mobile, for: staging, format: :ofrep))
        .to include("flags" => [ include("key" => "homeTabs", "value" => true) ])
    end
  end

  describe "apply_at:" do
    it "takes :live or :launch on an exposed flag" do
      expect(flag(apply_at: "launch").apply_at).to eq(:launch)
      expect(flag.apply_at).to be_nil
      expect { flag(apply_at: :reboot) }.to raise_error(StandardFlags::DefinitionError, /apply_at: must be one of \[:live, :launch\]/)
      expect { flag(expose: nil, apply_at: :live) }.to raise_error(StandardFlags::DefinitionError, /apply_at: only applies to a flag with expose:/)
    end

    it "goes in the OpenFeature provider's flag metadata" do
      define_flags { kill_switch :ai, owner: "assistant", expose: { mobile: :chat }, apply_at: :launch }
      metadata = StandardFlags::OpenFeature::Provider.new.send(:metadata_for, StandardFlags.registry[:ai])
      expect(metadata).to eq("kind" => "kill_switch", "apply_at" => "launch")
    end
  end

  describe "in the manifest" do
    before do
      define_flags do
        flag :home_tabs, owner: "mobile", remove_by: "2027-01-01", final: true, expose: { mobile: :homeTabs },
                         platform_default: { web: true, ios: { "staging" => true } }, apply_at: :launch
        kill_switch :ai, owner: "assistant", expose: { mobile: :chat }
      end
    end

    let(:manifest) { StandardFlags::Tooling::Manifest.new.to_h }

    it "lists them only where declared, platforms and environments sorted" do
      tabs, ai = manifest["flags"].sort_by { |entry| entry["key"] }.reverse
      expect(tabs).to include("platform_default" => { "ios" => { "staging" => true }, "web" => true }, "apply_at" => "launch")
      expect(tabs["platform_default"].keys).to eq(%w[ios web])
      expect(ai.keys).not_to include("platform_default", "apply_at")
    end

    it "validates against conformance/schema/manifest.schema.json and reads back" do
      schema = JSONSchemer.schema(Pathname.new(ConformanceRegistry.path("schema/manifest.schema.json")))
      expect(schema.validate(manifest).map { |error| error["error"] }).to eq([])
      expect(StandardFlags::Tooling::Manifest.read(JSON.generate(manifest)).wire("mobile", "homeTabs")).to have_attributes(type: "boolean")
    end
  end
end
