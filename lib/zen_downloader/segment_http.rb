# frozen_string_literal: true

require "net/http"
require "uri"

module ZenDownloader
  # Plain GETs for HLS playlists and segments, with timeouts, a bounded
  # retry and one kept-alive connection per host. Not thread-safe: each
  # thread uses its own instance.
  class SegmentHttp
    OPEN_TIMEOUT = 10
    READ_TIMEOUT = 30
    MAX_ATTEMPTS = 4
    BACKOFF_BASE_SECONDS = 1

    class ResponseError < StandardError; end

    def initialize(sleeper: ->(seconds) { sleep(seconds) })
      @sleeper = sleeper
      @connections = {}
    end

    def get(url)
      with_retry(url) do
        body = +""
        request(url) { |response| response.read_body { |chunk| body << chunk } }
        raise ResponseError, "empty response" if body.empty?

        body
      end
    end

    def download(url, path)
      with_retry(url) do
        File.open(path, "wb") do |file|
          request(url) { |response| response.read_body { |chunk| file.write(chunk) } }
        end
        raise ResponseError, "empty response" if File.zero?(path)
      end
    end

    def close
      @connections.each_value { |connection| connection.finish if connection.started? }
      @connections.clear
    end

    private

    def with_retry(url)
      attempt = 1
      begin
        yield
      rescue StandardError => e
        # A failed connection may be half-read; never reuse it.
        close
        unless attempt < MAX_ATTEMPTS
          raise Error, "Could not download #{url} after #{MAX_ATTEMPTS} attempts (#{e.class}: #{e.message}). " \
                       "Check the network connection; the video was not saved and the next run retries it."
        end

        @sleeper.call(BACKOFF_BASE_SECONDS * (2**(attempt - 1)))
        attempt += 1
        retry
      end
    end

    def request(url)
      uri = URI(url)
      connection(uri).request(Net::HTTP::Get.new(uri.request_uri)) do |response|
        raise ResponseError, "HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)

        yield response
      end
    end

    def connection(uri)
      key = [uri.scheme, uri.host, uri.port]
      @connections[key] ||= Net::HTTP.new(uri.host, uri.port).tap do |http|
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = OPEN_TIMEOUT
        http.read_timeout = READ_TIMEOUT
        http.start
      end
    end
  end
end
