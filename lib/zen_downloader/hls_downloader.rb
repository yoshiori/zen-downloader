# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"

module ZenDownloader
  # Turns an HLS URL into a local mp4: fetches the segments in parallel
  # through the shared SegmentPool, then lets ffmpeg only remux the local
  # files. ffmpeg reading the URL itself fetches one ~3 s segment at a time
  # at ~1 s per request, which made a 104-minute lesson take ~34 minutes.
  #
  # Archived live lessons can also be trimmed, at segment boundaries and
  # without re-encoding: the lead-in before the lesson's start offset is
  # never fetched, and a silence that runs to the end is cut before the remux.
  class HlsDownloader
    # The playlist uses a feature this class does not implement; the caller
    # should download the URL with ffmpeg directly instead.
    class UnsupportedPlaylist < Error; end

    # What to cut from a video. head_seconds: lead-in to drop (whole segments
    # within it). trailing_silence: whether to cut a silence that runs to the end.
    Trim = Struct.new(:head_seconds, :trailing_silence, keyword_init: true)

    # Seconds actually cut, and why the end was kept when detection did not work.
    TrimResult = Struct.new(:head_seconds, :tail_seconds, :warning, keyword_init: true) do
      def summary
        cuts = []
        cuts << "#{head_seconds.round} s of lead-in" if head_seconds.positive?
        cuts << "#{tail_seconds.round} s of trailing silence" if tail_seconds.positive?
        text = cuts.empty? ? "nothing trimmed" : "trimmed #{cuts.join(' and ')}"
        warning ? "#{text}; warning: #{warning}" : text
      end
    end

    TMPDIR_PREFIX = "zen_hls_"
    LOCAL_PLAYLIST_NAME = "local.m3u8"
    TEMP_OUTPUT_NAME = "output.mp4"
    COMPLETE = 1.0

    # Shorter silences at the end are kept: a pause, not the dead air
    # after the lecture (measured: 118-157 s).
    MIN_TRAILING_SILENCE = 10
    # Kept after the silence starts so the last word is not clipped.
    TAIL_MARGIN = 2
    # The silence_end ffmpeg prints at the end of the input can fall a little
    # short of the playlist's #EXTINF total.
    TRAILING_END_TOLERANCE = 3
    # A "trailing silence" covering more than this much of the video means a
    # mute or broken recording, not dead air; nothing is cut then.
    MIN_KEPT_FRACTION = 0.5

    # A local playlist needs the file protocol, and segment names whose
    # extensions ffmpeg's HLS demuxer may not list by default (e.g. .m4s).
    LOCAL_PLAYLIST_INPUT_OPTIONS = [
      "-protocol_whitelist", "file",
      "-allowed_extensions", "ALL"
    ].freeze

    class FfmpegRemuxer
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

    # Lists the silences in the audio of a local playlist with ffmpeg's
    # silencedetect filter. Raises Error when ffmpeg fails or prints
    # something it cannot read.
    class FfmpegSilenceDetector
      # Seconds as ffmpeg prints them; end is nil when the silence lasts to
      # the end of the input and ffmpeg printed no silence_end for it.
      Silence = Struct.new(:start, :end)

      NOISE_THRESHOLD = "-50dB"
      # Info level, since that is where silencedetect prints its findings.
      GLOBAL_OPTIONS = ["-hide_banner", "-nostats", "-loglevel", "info"].freeze
      SILENCE_LINE = /silence_(start|end):\s*([^\s|]+)/
      STDERR_EXCERPT_LINES = 3

      def self.parse(stderr)
        silences = []
        stderr.to_s.scan(SILENCE_LINE) do |kind, value|
          seconds = Float(value, exception: false)
          raise Error, "unreadable silence_#{kind} value #{value.inspect} in ffmpeg's output" unless seconds&.finite?

          open = silences.last && silences.last.end.nil?
          if kind == "start"
            raise Error, "ffmpeg printed silence_start #{value} before the previous silence ended" if open

            silences << Silence.new(seconds, nil)
          else
            raise Error, "ffmpeg printed silence_end #{value} without a silence_start" unless open

            silences.last.end = seconds
          end
        end
        silences
      end

      def command(playlist_path)
        ["ffmpeg", *GLOBAL_OPTIONS, *LOCAL_PLAYLIST_INPUT_OPTIONS, "-i", playlist_path,
         "-vn", "-af", "silencedetect=noise=#{NOISE_THRESHOLD}:d=#{MIN_TRAILING_SILENCE}", "-f", "null", "-"]
      end

      def call(playlist_path)
        _stdout, stderr, status = Open3.capture3(*command(playlist_path))
        unless status.success?
          excerpt = stderr.to_s.lines.last(STDERR_EXCERPT_LINES).join.strip
          raise Error, "ffmpeg silencedetect failed (exit code: #{status.exitstatus.inspect}): #{excerpt}"
        end

        self.class.parse(stderr)
      end
    end

    def initialize(pool:, http: SegmentHttp.new, remuxer: FfmpegRemuxer.new,
                   silence_detector: FfmpegSilenceDetector.new, tmp_root: nil)
      @pool = pool
      @http = http
      @remuxer = remuxer
      @silence_detector = silence_detector
      @tmp_root = tmp_root
    end

    # Yields the fraction of the segments fetched (0.0..1.0). Returns a
    # TrimResult when trim (a Trim) was given, otherwise nil. Raises
    # UnsupportedPlaylist before downloading any segment, or Error.
    def download(url, output_path, trim: nil)
      full = media_playlist(url)
      playlist = trim ? full.drop_leading(trim.head_seconds) : full
      result = nil

      # Dir.mktmpdir removes the directory however the block exits.
      Dir.mktmpdir(TMPDIR_PREFIX, @tmp_root) do |dir|
        files = playlist.resources.map { |resource| [resource.url, File.join(dir, resource.local_name)] }
        @pool.fetch_all(files) { |done, total| yield done.fdiv(total) if block_given? }
        verify_downloaded(files)

        local_playlist = File.join(dir, LOCAL_PLAYLIST_NAME)
        File.write(local_playlist, playlist.to_local)
        if trim
          head_seconds = full.duration - playlist.duration
          kept, warning = trailing_silence_cut(playlist, local_playlist, trim, head_seconds)
          File.write(local_playlist, kept.to_local) unless kept.equal?(playlist)
          result = TrimResult.new(head_seconds: head_seconds, tail_seconds: playlist.duration - kept.duration,
                                  warning: warning)
        end

        temp_output = File.join(dir, TEMP_OUTPUT_NAME)
        @remuxer.call(local_playlist, temp_output)
        FileUtils.mv(temp_output, output_path)
      end
      yield COMPLETE if block_given?
      result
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

    # Returns [the playlist to remux, warning or nil]. Fails open: whatever
    # goes wrong, the end of the video is kept rather than the video lost.
    def trailing_silence_cut(playlist, local_playlist, trim, head_seconds)
      return [playlist, nil] unless trim.trailing_silence

      duration = playlist.duration
      silence_start = trailing_silence_start(@silence_detector.call(local_playlist), duration, head_seconds)
      return [playlist, nil] unless silence_start

      cut_at = silence_start + TAIL_MARGIN
      if cut_at < duration * MIN_KEPT_FRACTION
        return [playlist, "the trailing silence starts at #{silence_start.round} s of #{duration.round} s and " \
                          "would cut more than half of the video, so the end was kept; check the recording"]
      end

      [playlist.keep_starting_before(cut_at), nil]
    rescue Error => e
      [playlist, "silence detection failed, so the end was kept: #{e.message}"]
    end

    # Start (in playlist seconds) of a silence that reaches the end of the
    # playlist and is long enough to cut, or nil. Only the last silence can
    # reach the end, so a break in the middle of the lecture is never cut.
    def trailing_silence_start(silences, duration, head_seconds)
      last = silences.last
      return nil unless last

      start = playlist_seconds(last.start, head_seconds)
      ends = last.end ? playlist_seconds(last.end, head_seconds) : duration
      return nil if ends < duration - TRAILING_END_TOLERANCE
      return nil if ends - start < MIN_TRAILING_SILENCE

      start
    end

    # ASSUMPTION (not verified against real ffmpeg yet): silencedetect times
    # count from the start of the local playlist, i.e. ffmpeg shifts the
    # first kept segment to 0 even though its MPEG-TS timestamps start at
    # about head_seconds. If ffmpeg turns out to print the original stream
    # timestamps, return `detected_seconds - head_seconds` instead.
    def playlist_seconds(detected_seconds, _head_seconds)
      detected_seconds
    end
  end
end
