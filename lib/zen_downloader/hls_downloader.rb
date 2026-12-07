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
  # never fetched, and long quiet stretches (the break in the middle, the
  # dead air at the end) are found in the fetched audio and cut before the
  # remux.
  class HlsDownloader
    # The playlist uses a feature this class does not implement; the caller
    # should download the URL with ffmpeg directly instead.
    class UnsupportedPlaylist < Error; end

    # What to cut from a video. head_seconds: lead-in to drop (whole segments
    # within it). quiet_stretches: whether to cut the breaks and the trailing
    # silence that QuietCuts finds in the audio.
    Trim = Struct.new(:head_seconds, :quiet_stretches, keyword_init: true)

    # Seconds actually cut (break_count: how many breaks), and why only the
    # lead-in was cut when the quiet stretches could not be.
    TrimResult = Struct.new(:head_seconds, :break_seconds, :break_count, :tail_seconds, :warning,
                            keyword_init: true) do
      def summary
        cuts = []
        cuts << "#{head_seconds.round} s of lead-in" if head_seconds.positive?
        cuts << "#{break_seconds.round} s of breaks (#{break_count})" if break_seconds.positive?
        cuts << "#{tail_seconds.round} s of trailing silence" if tail_seconds.positive?
        text = cuts.empty? ? "nothing trimmed" : "trimmed #{sentence(cuts)}"
        warning ? "#{text}; warning: #{warning}" : text
      end

      private

      def sentence(items)
        items.size <= 2 ? items.join(" and ") : "#{items[0...-1].join(', ')} and #{items.last}"
      end
    end

    # The playlist left after cutting the quiet stretches, and what was cut.
    QuietCut = Struct.new(:kept, :break_seconds, :break_count, :tail_seconds, :warning, keyword_init: true)

    TMPDIR_PREFIX = "zen_hls_"
    LOCAL_PLAYLIST_NAME = "local.m3u8"
    TEMP_OUTPUT_NAME = "output.mp4"
    COMPLETE = 1.0

    # Quiet stretches covering more than this much of the fetched video mean
    # a mute or broken recording, not breaks and dead air; nothing is cut then.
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

    # Measures the RMS level of each second of the audio of a local
    # playlist with ffmpeg's astats filter. Raises Error when ffmpeg fails or
    # prints something it cannot read.
    class FfmpegLoudnessMeter
      GLOBAL_OPTIONS = ["-nostdin", "-hide_banner", "-nostats", "-loglevel", "error"].freeze
      LEVEL_KEY = "lavfi.astats.Overall.RMS_level"
      # Resampled to 8 kHz and cut into 8000-sample frames, astats reports
      # one level per second (about 3 s of work for a 92-minute lesson).
      # ametadata prints it to stdout ("file=-").
      FILTER = "aresample=8000,asetnsamples=n=8000:p=0,astats=metadata=1:reset=1," \
               "ametadata=print:key=#{LEVEL_KEY}:file=-".freeze
      LEVEL_LINE = /^#{Regexp.escape(LEVEL_KEY)}=(\S*)/
      # astats prints this for a second of digital silence.
      SILENCE_VALUE = "-inf"
      STDERR_EXCERPT_LINES = 3

      # Levels in dB, one per second in order; -Infinity for digital silence.
      def self.parse(stdout)
        levels = stdout.to_s.scan(LEVEL_LINE).map do |(value)|
          next -Float::INFINITY if value == SILENCE_VALUE

          level = Float(value, exception: false)
          raise Error, "unreadable loudness value #{value.inspect} in ffmpeg's output" unless level&.finite?

          level
        end
        raise Error, "ffmpeg printed no loudness values (is there an audio stream?)" if levels.empty?

        levels
      end

      def command(playlist_path)
        ["ffmpeg", *GLOBAL_OPTIONS, *LOCAL_PLAYLIST_INPUT_OPTIONS, "-i", playlist_path,
         "-vn", "-af", FILTER, "-f", "null", "-"]
      end

      def call(playlist_path)
        stdout, stderr, status = Open3.capture3(*command(playlist_path))
        unless status.success?
          excerpt = stderr.to_s.lines.last(STDERR_EXCERPT_LINES).join.strip
          raise Error, "ffmpeg loudness measurement failed (exit code: #{status.exitstatus.inspect}): #{excerpt}"
        end

        self.class.parse(stdout)
      end
    end

    def initialize(pool:, http: SegmentHttp.new, remuxer: FfmpegRemuxer.new,
                   loudness_meter: FfmpegLoudnessMeter.new, tmp_root: nil)
      @pool = pool
      @http = http
      @remuxer = remuxer
      @loudness_meter = loudness_meter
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
          cut = quiet_cut(playlist, local_playlist, trim)
          File.write(local_playlist, cut.kept.to_local) unless cut.kept.equal?(playlist)
          result = TrimResult.new(head_seconds: head_seconds, **cut.to_h.except(:kept))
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

    # Fails open: whatever goes wrong, the video is kept whole after the
    # lead-in rather than lost. The measured times count from the start of
    # the head-trimmed local playlist (ffmpeg shifts its first segment to 0;
    # checked on real segments), the same clock as drop_within.
    def quiet_cut(playlist, local_playlist, trim)
      return uncut(playlist) unless trim.quiet_stretches

      plan = QuietCuts.plan(@loudness_meter.call(local_playlist))
      kept = playlist.drop_within(plan.intervals)
      return uncut(playlist) if kept.equal?(playlist)

      duration = playlist.duration
      if kept.duration < duration * MIN_KEPT_FRACTION
        return uncut(playlist, "the quiet stretches would cut #{(duration - kept.duration).round} s of " \
                               "#{duration.round} s, more than half of the video, so only the lead-in was cut; " \
                               "check the recording")
      end

      without_breaks = playlist.drop_within(plan.breaks)
      QuietCut.new(kept: kept, break_seconds: duration - without_breaks.duration,
                   break_count: plan.breaks.count { |interval| !playlist.drop_within([interval]).equal?(playlist) },
                   tail_seconds: without_breaks.duration - kept.duration, warning: nil)
    rescue Error => e
      uncut(playlist, "loudness measurement failed, so only the lead-in was cut: #{e.message}")
    end

    def uncut(playlist, warning = nil)
      QuietCut.new(kept: playlist, break_seconds: 0, break_count: 0, tail_seconds: 0, warning: warning)
    end
  end
end
