# frozen_string_literal: true

RSpec.describe Kettle::Dev::ProbeDispatch do
  let(:checker) { double("checker", visible?: true, published?: false) }
  let(:poller) do
    Kettle::Dev::RegistryAvailability::Poller.new(source: "https://gem.coop", upstream: "https://rubygems.org", timeout: 100, checker: checker)
  end

  it "answers a client request through the central dispatcher" do
    Dir.mktmpdir do |dir|
      server = described_class::Server.new(dir: dir, poller: poller, tick: 0.01).start
      begin
        answer = described_class::Client.await(dir: dir, gem_name: "mygem", version: "1.2.3", result_timeout: 5)
        expect(answer).to include("outcome" => "ok")
      ensure
        server.stop
      end
    end
  end

  it "serves several members from one poller" do
    Dir.mktmpdir do |dir|
      server = described_class::Server.new(dir: dir, poller: poller, tick: 0.01).start
      begin
        answers = %w[a b c].map do |name|
          Thread.new { described_class::Client.await(dir: dir, gem_name: name, version: "1", result_timeout: 5) } # rubocop:disable ThreadSafety/NewThread -- simulates concurrent member processes.
        end.map(&:value)
        expect(answers.map { |answer| answer["outcome"] }).to eq(%w[ok ok ok])
        expect(poller.pending).to be_empty
      ensure
        server.stop
      end
    end
  end

  it "returns nil when no dispatcher claims the request, so the caller polls locally" do
    Dir.mktmpdir do |dir|
      ticks = 0
      clock = -> { ticks += 5.0 }
      answer = described_class::Client.await(dir: dir, gem_name: "mygem", version: "1", result_timeout: 5, sleeper: ->(_) {}, clock: clock)
      expect(answer).to be_nil
      expect(Dir.glob(File.join(dir, "*.req"))).to be_empty
    end
  end

  it "reads the dispatch dir from the environment" do
    expect(described_class.dir_from_env("KETTLE_RELEASE_PROBE_DISPATCH_DIR" => "/x")).to eq("/x")
    expect(described_class.dir_from_env({})).to be_nil
  end
end
