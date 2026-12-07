# frozen_string_literal: true

require "spec_helper"

RSpec.describe ZenDownloader::SegmentPool do
  # Stands in for SegmentHttp; records how many downloads run at once.
  class FakeSegmentHttp
    attr_reader :closed

    def initialize(tracker, fail_urls: [])
      @tracker = tracker
      @fail_urls = fail_urls
    end

    def download(url, path)
      @tracker.enter
      sleep 0.01
      raise ZenDownloader::Error, "boom #{url}" if @fail_urls.include?(url)

      @tracker.downloaded << [url, path]
    ensure
      @tracker.leave
    end

    def close
      @closed = true
    end
  end

  class ConcurrencyTracker
    attr_reader :max, :downloaded

    def initialize
      @mutex = Mutex.new
      @current = 0
      @max = 0
      @downloaded = Queue.new
    end

    def enter
      @mutex.synchronize do
        @current += 1
        @max = [@max, @current].max
      end
    end

    def leave
      @mutex.synchronize { @current -= 1 }
    end
  end

  let(:tracker) { ConcurrencyTracker.new }
  let(:https) { [] }

  def pool(size:, fail_urls: [])
    @pool = described_class.new(size: size, http_factory: lambda {
      FakeSegmentHttp.new(tracker, fail_urls: fail_urls).tap { |h| https << h }
    })
  end

  def jobs(prefix, count)
    Array.new(count) { |i| ["https://x/#{prefix}#{i}.ts", "/tmp/#{prefix}#{i}.ts"] }
  end

  after { @pool&.shutdown }

  it "defaults to 12 connections" do
    expect(described_class::DEFAULT_SIZE).to eq(12)
  end

  it "downloads every job and reports progress up to the total" do
    progress = []
    pool(size: 3).fetch_all(jobs("a", 5)) { |done, total| progress << [done, total] }
    expect(tracker.downloaded.size).to eq(5)
    expect(progress.last).to eq([5, 5])
    expect(progress.map(&:first)).to eq([1, 2, 3, 4, 5])
  end

  it "caps concurrent downloads across all videos sharing the pool" do
    shared = pool(size: 3)
    videos = 4.times.map { |v| Thread.new { shared.fetch_all(jobs("v#{v}-", 6)) } }
    videos.each(&:join)
    expect(tracker.downloaded.size).to eq(24)
    expect(tracker.max).to eq(3)
  end

  it "raises the first failure after the video's other jobs have stopped, and skips its queued jobs" do
    failing = "https://x/a0.ts"
    expect { pool(size: 1, fail_urls: [failing]).fetch_all(jobs("a", 4)) }
      .to raise_error(ZenDownloader::Error, /boom/)
    expect(tracker.downloaded.size).to eq(0)
  end

  it "keeps serving other videos after one video failed" do
    shared = pool(size: 2, fail_urls: ["https://x/bad0.ts"])
    expect { shared.fetch_all(jobs("bad", 3)) }.to raise_error(ZenDownloader::Error)
    shared.fetch_all(jobs("good", 3))
    good = Array.new(tracker.downloaded.size) { tracker.downloaded.pop }.count { |url, _| url.include?("good") }
    expect(good).to eq(3)
  end

  it "closes the workers' connections on shutdown" do
    pool(size: 2).fetch_all(jobs("a", 2))
    @pool.shutdown
    expect(https).to all(have_attributes(closed: true))
  end
end
