require "spec_helper"

# Runs conformance/srm.json: exposure counts and weights in, the sample
# ratio check out. p-values compare with a relative tolerance of 1e-6.
RSpec.describe "sample ratio conformance fixtures" do
  fixture = ConformanceRegistry.load(ConformanceRegistry.path("srm.json"))

  fixture.fetch("cases").each do |example|
    it example.fetch("name") do
      result = StandardFlags::SRM.test(example.fetch("counts"), example.fetch("weights"), minimum: example.fetch("minimum"))
      expected = example.fetch("expected")
      expect([ result.status.to_s, result.total, result.df ]).to eq(expected.values_at("status", "total", "df"))
      expect(result.chi2&.round(6)).to eq(expected["chi2"])
      if expected["p"].nil?
        expect(result.p).to be_nil
      else
        expect(result.p).to be_within([ expected["p"].abs * 1e-6, 1e-300 ].max).of(expected["p"])
      end
    end
  end
end
