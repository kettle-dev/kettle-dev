# frozen_string_literal: true

RSpec.describe Kettle::Dev::RegistryAvailability do
  let(:source) { "https://gem.coop" }
  let(:upstream) { "https://rubygems.org" }

  describe Kettle::Dev::RegistryAvailability::Checker do
    def response(klass, body = "")
      instance_double(klass, body: body).tap do |res|
        allow(res).to receive(:is_a?) { |k| klass <= k || klass == k }
      end
    end

    it "is visible when the compact index lists the version and the artifact is reachable" do
      index = "---\n1.2.2 dep:>= 1|checksum:aa\n1.2.3 dep:>= 1|checksum:bb\n"
      allow(described_class).to receive(:get) do |uri, head:|
        head ? Net::HTTPOK.new("1.1", "200", "OK") : response(Net::HTTPOK, index)
      end
      expect(described_class.visible?("mygem", "1.2.3", source: source)).to be(true)
    end

    it "matches platform-suffixed index lines but not prefixes of other versions" do
      allow(described_class).to receive(:get) { |_uri, head:| head ? Net::HTTPOK.new("1.1", "200", "OK") : response(Net::HTTPOK, "1.2.30 x\n1.2.3-java x\n") }
      expect(described_class.index_lists_version?("mygem", "1.2.3", source: source)).to be(true)
      allow(described_class).to receive(:get) { |_uri, head:| response(Net::HTTPOK, "1.2.30 x\n") }
      expect(described_class.index_lists_version?("mygem", "1.2.3", source: source)).to be(false)
    end

    it "is not visible when the index lacks the version, without touching the artifact" do
      allow(described_class).to receive(:get).once { response(Net::HTTPOK, "1.0.0 x\n") }
      expect(described_class.visible?("mygem", "1.2.3", source: source)).to be(false)
    end

    it "is not visible on a 404 index" do
      allow(described_class).to receive(:get) { response(Net::HTTPNotFound) }
      expect(described_class.visible?("mygem", "1.2.3", source: source)).to be(false)
    end

    it "returns nil (unknown, never absent) on network errors" do
      allow(described_class).to receive(:get).and_raise(Errno::ECONNREFUSED)
      expect(described_class.visible?("mygem", "1.2.3", source: source)).to be_nil
      expect(described_class.published?("mygem", "1.2.3", source: upstream)).to be_nil
    end
  end

  describe Kettle::Dev::RegistryAvailability::Poller do
    let(:now) { [0.0] }
    let(:checker) { double("checker", visible?: false, published?: false) }
    let(:poller) do
      described_class.new(source: source, upstream: upstream, timeout: 100, base_interval: 3, max_interval: 30, checker: checker, clock: -> { now.first })
    end

    it "resolves :ok as soon as the mirror serves the version" do
      watch = poller.add("mygem", "1.2.3")
      allow(checker).to receive(:visible?).and_return(true)
      expect(poller.poll_once).to eq([watch])
      expect(watch.outcome).to eq(:ok)
      expect(poller.pending?).to be(false)
    end

    it "dedupes watches and polls many gems in one pass" do
      a = poller.add("a", "1")
      expect(poller.add("a", "1")).to equal(a)
      poller.add("b", "1")
      allow(checker).to receive(:visible?) { |name, *| name == "a" }
      expect(poller.poll_once.map(&:gem_name)).to eq(["a"])
      expect(poller.pending.map(&:gem_name)).to eq(["b"])
    end

    it "backs off between checks and only re-checks watches that are due" do
      watch = poller.add("mygem", "1.2.3")
      poller.poll_once
      expect(watch.attempts).to eq(1)
      poller.poll_once
      expect(watch.attempts).to eq(1) # not due yet
      now[0] = 3.0
      poller.poll_once
      expect(watch.attempts).to eq(2)
      expect(poller.interval(1)).to eq(3)
      expect(poller.interval(30)).to eq(30)
    end

    it "resolves :upstream_only at the deadline when the push target serves it" do
      watch = poller.add("mygem", "1.2.3")
      allow(checker).to receive(:published?).and_return(true)
      poller.poll_once
      now[0] = 101.0
      poller.poll_once
      expect(watch.outcome).to eq(:upstream_only)
    end

    it "resolves :failed at the deadline when neither registry serves it" do
      watch = poller.add("mygem", "1.2.3")
      poller.poll_once
      now[0] = 101.0
      poller.poll_once
      expect(watch.outcome).to eq(:failed)
    end

    it "treats an unknown (nil) mirror answer as not yet visible" do
      watch = poller.add("mygem", "1.2.3")
      allow(checker).to receive(:visible?).and_return(nil)
      poller.poll_once
      expect(watch.resolved?).to be(false)
    end
  end
end
