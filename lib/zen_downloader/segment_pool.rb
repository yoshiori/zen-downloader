# frozen_string_literal: true

module ZenDownloader
  # A fixed set of worker threads that download HLS segments for every
  # video of the process. Videos are fetched several at a time, so a
  # per-video limit would multiply the open connections; one shared pool
  # caps them globally. Each worker keeps its own kept-alive connection.
  class SegmentPool
    DEFAULT_SIZE = 12
    STOP = Object.new.freeze

    # The segments of one fetch_all call. Once one fails, the rest are
    # skipped so the video fails fast without holding the pool.
    class Batch
      attr_reader :results

      def initialize
        @results = Queue.new
        @cancelled = false
      end

      def cancel
        @cancelled = true
      end

      def cancelled?
        @cancelled
      end
    end

    Job = Struct.new(:batch, :url, :path)

    def initialize(size: DEFAULT_SIZE, http_factory: -> { SegmentHttp.new })
      @size = size
      @http_factory = http_factory
      @queue = Queue.new
      @workers = []
      @mutex = Mutex.new
    end

    # Downloads each [url, path] pair, yielding (done, total) after each
    # success. Returns when all are written; otherwise raises the first
    # error once none of this call's downloads is still running.
    def fetch_all(jobs)
      start_workers
      batch = Batch.new
      # Queue a video's segments together so videos finish one after another
      # instead of all at the end: less temp space at once, and an
      # interrupted run keeps the videos already done.
      @mutex.synchronize { jobs.each { |url, path| @queue << Job.new(batch, url, path) } }

      done = 0
      first_error = nil
      jobs.size.times do
        outcome = batch.results.pop
        if outcome.is_a?(Exception)
          first_error ||= outcome
          batch.cancel
        elsif outcome == :done && !first_error
          done += 1
          yield done, jobs.size if block_given?
        end
      end
      raise first_error if first_error
    ensure
      # Also reached when the calling thread is killed or interrupted.
      batch&.cancel
    end

    def shutdown
      workers = @mutex.synchronize { @workers.dup.tap { @workers.clear } }
      workers.each { @queue << STOP }
      workers.each(&:join)
    end

    private

    def start_workers
      @mutex.synchronize do
        next unless @workers.empty?

        @size.times { @workers << Thread.new { work } }
      end
    end

    def work
      http = @http_factory.call
      while (job = @queue.pop) != STOP
        job.batch.results << run(http, job)
      end
    ensure
      http&.close
    end

    def run(http, job)
      return :skipped if job.batch.cancelled?

      http.download(job.url, job.path)
      :done
    rescue StandardError => e
      job.batch.cancel
      e
    end
  end
end
