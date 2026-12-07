# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe ZenDownloader::SegmentHttp do
  let(:sleeps) { [] }
  let(:http) { described_class.new(sleeper: ->(seconds) { sleeps << seconds }) }
  let(:url) { "https://cdn.example.com/vod/seg-0.ts?token=t1" }

  after { http.close }

  describe "#get" do
    it "returns the body" do
      stub_request(:get, url).to_return(status: 200, body: "#EXTM3U\n")
      expect(http.get(url)).to eq("#EXTM3U\n")
    end

    it "retries a failed request with growing backoff and then succeeds" do
      stub_request(:get, url)
        .to_return({ status: 503 }, { status: 200, body: "" }) # an empty body also counts as a failure
        .then.to_raise(Net::ReadTimeout)
        .then.to_return(status: 200, body: "ok")
      expect(http.get(url)).to eq("ok")
      expect(sleeps).to eq([1, 2, 4])
    end

    it "raises ZenDownloader::Error naming the cause and the retry when every attempt fails" do
      stub_request(:get, url).to_return(status: 404, body: "nope")
      expect { http.get(url) }
        .to raise_error(ZenDownloader::Error, /4 attempts.*HTTP 404.*next run/m)
      expect(a_request(:get, url)).to have_been_made.times(described_class::MAX_ATTEMPTS)
    end
  end

  describe "#download" do
    it "writes the body to the file" do
      stub_request(:get, url).to_return(status: 200, body: "TSDATA")
      Dir.mktmpdir do |dir|
        path = File.join(dir, "segment_000000.ts")
        http.download(url, path)
        expect(File.binread(path)).to eq("TSDATA")
      end
    end

    it "overwrites a partial file from a failed attempt" do
      stub_request(:get, url).to_raise(Errno::ECONNRESET).then.to_return(status: 200, body: "TSDATA")
      Dir.mktmpdir do |dir|
        path = File.join(dir, "segment_000000.ts")
        File.write(path, "PARTIAL-GARBAGE")
        http.download(url, path)
        expect(File.binread(path)).to eq("TSDATA")
      end
    end
  end

  it "sets explicit open and read timeouts on its connections" do
    stub_request(:get, url).to_return(status: 200, body: "ok")
    started = []
    allow(Net::HTTP).to receive(:new).and_wrap_original do |original, *args|
      original.call(*args).tap { |connection| started << connection }
    end
    http.get(url)
    expect(started.map { |c| [c.open_timeout, c.read_timeout] })
      .to eq([[described_class::OPEN_TIMEOUT, described_class::READ_TIMEOUT]])
  end

  it "reuses one connection per host for consecutive requests" do
    other = "https://cdn.example.com/vod/seg-1.ts"
    stub_request(:get, url).to_return(status: 200, body: "a")
    stub_request(:get, other).to_return(status: 200, body: "b")
    allow(Net::HTTP).to receive(:new).and_call_original
    http.get(url)
    http.get(other)
    expect(Net::HTTP).to have_received(:new).once
  end
end
