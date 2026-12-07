# frozen_string_literal: true

require "uri"

module ZenDownloader
  # Pure parser for the parts of HLS (RFC 8216) that HlsDownloader needs.
  # It does no I/O: callers fetch the text and pass the URL it came from.
  module HlsPlaylist
    HEADER = "#EXTM3U"
    STREAM_INF = "#EXT-X-STREAM-INF:"
    # Quoted values may contain commas (CODECS="avc1...,mp4a...").
    ATTRIBUTE_PATTERN = /([A-Z0-9-]+)=("[^"]*"|[^,]*)/

    module_function

    def parse(text, url)
      lines = text.to_s.each_line.map(&:chomp)
      return MediaPlaylist.new([], url, "the response is not an HLS playlist") unless lines.first&.start_with?(HEADER)

      if lines.any? { |line| line.start_with?(STREAM_INF) }
        MasterPlaylist.new(lines, url)
      else
        MediaPlaylist.new(lines, url)
      end
    end

    def attributes(tag_line)
      list = tag_line.split(":", 2)[1].to_s
      list.scan(ATTRIBUTE_PATTERN).to_h { |key, value| [key, value.delete_prefix('"').delete_suffix('"')] }
    end

    def uri_line?(line)
      !line.strip.empty? && !line.start_with?("#")
    end

    class MasterPlaylist
      Variant = Struct.new(:bandwidth, :url)

      attr_reader :variants

      def initialize(lines, url)
        @variants = []
        @has_rendition_playlists = false
        pending_bandwidth = nil
        lines.each do |line|
          if line.start_with?(STREAM_INF)
            pending_bandwidth = HlsPlaylist.attributes(line)["BANDWIDTH"].to_i
          elsif line.start_with?("#EXT-X-MEDIA:")
            @has_rendition_playlists ||= HlsPlaylist.attributes(line).key?("URI")
          elsif pending_bandwidth && HlsPlaylist.uri_line?(line)
            @variants << Variant.new(pending_bandwidth, URI.join(url, line.strip).to_s)
            pending_bandwidth = nil
          end
        end
      end

      def master?
        true
      end

      # Players start with the first variant, which on the real service is
      # the lowest quality, so pick by bandwidth instead.
      def best_variant_url
        variants.max_by(&:bandwidth)&.url
      end

      def unsupported_reason
        # Audio (or subtitles) in their own playlists would be lost by
        # fetching only the video variant.
        return "the master playlist has alternate renditions (#EXT-X-MEDIA with URI)" if @has_rendition_playlists
        return "the master playlist has no variants" if variants.empty?

        nil
      end
    end

    class MediaPlaylist
      # One file to fetch: an init segment (#EXT-X-MAP) or a media segment.
      Resource = Struct.new(:url, :local_name)
      # A resource or local playlist line, with the index of the media
      # segment it belongs to, or nil when it is kept whatever is trimmed.
      Owned = Struct.new(:segment, :value)

      SEGMENT_NAME_FORMAT = "segment_%06d%s"
      INIT_NAME_FORMAT = "init_%d%s"
      DEFAULT_EXTENSION = ".ts"
      SAFE_EXTENSION = /\A\.[A-Za-z0-9]{1,5}\z/
      MAP_TAG = "#EXT-X-MAP:"
      EXTINF_TAG = "#EXTINF:"
      DISCONTINUITY_TAG = "#EXT-X-DISCONTINUITY"
      DISCONTINUITY_LINE = /\A#EXT-X-DISCONTINUITY\s*\z/
      # Tags that apply to the next segment only, so they go with it when the
      # segment is trimmed. Every other tag (header, #EXT-X-MAP, #EXT-X-ENDLIST)
      # is kept.
      SEGMENT_TAG = /\A#(EXTINF:|EXT-X-BYTERANGE|EXT-X-DISCONTINUITY\s*\z|EXT-X-PROGRAM-DATE-TIME:|EXT-X-GAP|EXT-X-BITRATE:)/

      def initialize(lines, url, reason = nil)
        @url = url
        @reason = reason
        @owned_resources = []
        @owned_lines = []
        @durations = []
        @pending_duration = nil
        @encryption = nil
        @byte_range = false
        @ended = false
        @map_count = 0
        @discontinuities = Set.new
        lines.each { |line| read_line(line) }
        restrict_to((0...segment_count).to_a)
      end

      def master?
        false
      end

      # Why HlsDownloader cannot fetch this playlist itself, or nil.
      def unsupported_reason
        return @reason if @reason
        return "segments are encrypted (#EXT-X-KEY METHOD=#{@encryption})" if @encryption
        return "segments use #EXT-X-BYTERANGE" if @byte_range
        return "the playlist has no #EXT-X-ENDLIST (live or unfinished)" unless @ended
        return "the playlist has no segments" if segment_count.zero?

        nil
      end

      def resources
        @owned_resources.select { |owned| kept?(owned) }.map(&:value)
      end

      # The same playlist with every URI replaced by its local file name, and
      # each segment that follows dropped ones in the middle marked as a
      # discontinuity, so that ffmpeg expects the jump in timestamps.
      def to_local
        unmarked = segments_after_gaps - @discontinuities
        @owned_lines.select { |owned| kept?(owned) }.flat_map do |owned|
          marker = unmarked.delete?(owned.segment) ? [DISCONTINUITY_TAG] : []
          [*marker, owned.value]
        end.map { |line| "#{line}\n" }.join
      end

      # Seconds, from #EXTINF, of the segments kept.
      def duration
        kept_durations.sum.to_f
      end

      # A copy without the leading segments that end within the first
      # `seconds`. Drops nothing rather than every segment.
      def drop_leading(seconds)
        drop_within([0..seconds])
      end

      # A copy without the segments lying entirely within one of the
      # intervals (Ranges of seconds from the start of this playlist, as its
      # kept segments play one after another). Drops nothing rather than
      # every segment.
      def drop_within(intervals)
        dropped = segment_bounds.map do |starts_at, ends_at|
          intervals.any? { |interval| interval.cover?(starts_at) && interval.cover?(ends_at) }
        end
        return self if dropped.none? || dropped.all?

        dup.tap { |copy| copy.restrict_to(@kept.reject.with_index { |_, position| dropped[position] }) }
      end

      protected

      def restrict_to(segment_indices)
        @kept = segment_indices
        @kept_set = segment_indices.to_set
      end

      private

      def segment_count
        @durations.size
      end

      def kept?(owned)
        owned.segment.nil? || @kept_set.include?(owned.segment)
      end

      def kept_durations
        @kept.map { |index| @durations[index] }
      end

      # [start, end] in seconds of each kept segment, played back to back.
      def segment_bounds
        total = 0
        kept_durations.map { |seconds| [total, total += seconds] }
      end

      def segments_after_gaps
        @kept.each_cons(2).filter_map { |previous, index| index if index > previous + 1 }.to_set
      end

      def read_line(line)
        if line.start_with?(MAP_TAG)
          @owned_lines << Owned.new(nil, add_map(line))
          return
        end

        if HlsPlaylist.uri_line?(line)
          @owned_lines << Owned.new(segment_count, add_resource(SEGMENT_NAME_FORMAT, segment_count, line.strip))
          @durations << (@pending_duration || 0)
          @pending_duration = nil
          return
        end

        note_tag(line)
        @owned_lines << Owned.new(line.match?(SEGMENT_TAG) ? segment_count : nil, line)
      end

      def note_tag(line)
        if line.start_with?(EXTINF_TAG)
          @pending_duration = parse_duration(line)
        elsif line.start_with?("#EXT-X-KEY:")
          method = HlsPlaylist.attributes(line)["METHOD"]
          @encryption ||= method unless method == "NONE"
        elsif line.start_with?("#EXT-X-BYTERANGE")
          @byte_range = true
        elsif line.match?(DISCONTINUITY_LINE)
          @discontinuities << segment_count
        elsif line.start_with?("#EXT-X-ENDLIST")
          @ended = true
        end
      end

      # Rational, so that summing thousands of segments stays exact.
      def parse_duration(line)
        value = line.delete_prefix(EXTINF_TAG).split(",", 2).first.to_s.strip
        Rational(value, exception: false) || 0
      end

      def add_map(line)
        uri = HlsPlaylist.attributes(line)["URI"]
        return line unless uri

        local_name = add_resource(INIT_NAME_FORMAT, @map_count, uri, segment: nil)
        @map_count += 1
        line.sub(%(URI="#{uri}"), %(URI="#{local_name}"))
      end

      def add_resource(format, index, uri, segment: index)
        absolute = URI.join(@url, uri).to_s
        local_name = format(format, index, extension(absolute))
        @owned_resources << Owned.new(segment, Resource.new(absolute, local_name))
        local_name
      end

      def extension(url)
        ext = File.extname(URI(url).path.to_s)
        ext.match?(SAFE_EXTENSION) ? ext : DEFAULT_EXTENSION
      end
    end
  end
end
