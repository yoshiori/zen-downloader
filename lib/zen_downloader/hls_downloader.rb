# frozen_string_literal: true

require "fileutils"
require "tmpdir"

module ZenDownloader
  # Turns an HLS URL into a local mp4: fetches the segments in parallel
  # through the shared SegmentPool, then lets ffmpeg only remux the local
  # files. ffmpeg reading the URL itself fetches one ~3 s segment at a time
  # at ~1 s per request, which made a 104-minute lesson take ~34 minutes.
  class HlsDownloader
    # The playlist uses a feature this class does not implement; the caller
    # should download the URL with ffmpeg directly instead.
    class UnsupportedPlaylist < Error; end

    TMPDIR_PREFIX = "zen_hls_"
    LOCAL_PLAYLIST_NAME = "local.m3u8"
    TEMP_OUTPUT_NAME = "output.mp4"
    COMPLETE = 1.0

    class FfmpegRemuxer
      # A local playlist needs the file protocol, and segment names whose
      # extensions ffmpeg's HLS demuxer may not list by default (e.g. .m4s).
      LOCAL_PLAYLIST_INPUT_OPTIONS = [
        "-protocol_whitelist", "file",
        "-allowed_extensions", "ALL"
      ].freeze
      # Same output flags as CLI#download_with_ffmpeg.
      OUTPUT_OPTIONS = [
        "-c", "copy",
        "-bsf:a", "aac_adtstoasc",
        "-y",
        "-loglevel", "error"
      ].freeze

      def command(playlist_path, output_path)
        ["ffmpeg", *LOCAL_PLAYLIST_INPUT_OPTIONS, "-i", playlist_path, *OUTPUT_OPTIONS, output_path]
      end

      def call(playlist_path, output_path)
        return if system(*command(playlist_path, output_path), out: File::NULL, err: File::NULL)

        raise Error, "ffmpeg failed to remux the downloaded segments (exit code: #{last_exit_code.inspect}). " \
                     "Check that ffmpeg is installed; the video was not saved and the next run retries it."
      end

      private

      def last_exit_code
        $?&.exitstatus
      end
    end

    def initialize(pool:, http: SegmentHttp.new, remuxer: FfmpegRemuxer.new, tmp_root: nil)
      @pool = pool
      @http = http
      @remuxer = remuxer
      @tmp_root = tmp_root
    end

    # Yields the fraction of the video done (0.0..1.0). Raises
    # UnsupportedPlaylist before downloading any segment, or Error.
    def download(url, output_path)
      playlist = media_playlist(url)

      # Dir.mktmpdir removes the directory however the block exits.
      Dir.mktmpdir(TMPDIR_PREFIX, @tmp_root) do |dir|
        files = playlist.resources.map { |resource| [resource.url, File.join(dir, resource.local_name)] }
        @pool.fetch_all(files) { |done, total| yield done.fdiv(total) if block_given? }
        verify_downloaded(files)

        local_playlist = File.join(dir, LOCAL_PLAYLIST_NAME)
        File.write(local_playlist, playlist.to_local)
        temp_output = File.join(dir, TEMP_OUTPUT_NAME)
        @remuxer.call(local_playlist, temp_output)
        FileUtils.mv(temp_output, output_path)
      end
      yield COMPLETE if block_given?
    ensure
      @http.close
    end

    private

    def media_playlist(url)
      playlist = HlsPlaylist.parse(@http.get(url), url)
      if playlist.master?
        ensure_supported(playlist)
        variant_url = playlist.best_variant_url
        playlist = HlsPlaylist.parse(@http.get(variant_url), variant_url)
        raise UnsupportedPlaylist, "the chosen variant is itself a master playlist" if playlist.master?
      end
      ensure_supported(playlist)
      playlist
    end

    def ensure_supported(playlist)
      reason = playlist.unsupported_reason
      raise UnsupportedPlaylist, reason if reason
    end

    # SegmentHttp already rejects empty bodies; this guards the invariant
    # that the mp4 is never built from a missing segment.
    def verify_downloaded(files)
      missing = files.reject { |_, path| File.size?(path) }
      return if missing.empty?

      raise Error, "#{missing.size} segment(s) missing after download (first: #{missing.first[0]}); " \
                   "the video was not saved and the next run retries it."
    end
  end
end
