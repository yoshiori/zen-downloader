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

      SEGMENT_NAME_FORMAT = "segment_%06d%s"
      INIT_NAME_FORMAT = "init_%d%s"
      DEFAULT_EXTENSION = ".ts"
      SAFE_EXTENSION = /\A\.[A-Za-z0-9]{1,5}\z/
      MAP_TAG = "#EXT-X-MAP:"

      attr_reader :resources

      def initialize(lines, url, reason = nil)
        @lines = lines
        @url = url
        @reason = reason
        @resources = []
        @local_lines = []
        @encryption = nil
        @byte_range = false
        @ended = false
        @segment_count = 0
        @map_count = 0
        lines.each { |line| read_line(line) }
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
        return "the playlist has no segments" if @segment_count.zero?

        nil
      end

      # The same playlist with every URI replaced by its local file name.
      def to_local
        @local_lines.map { |line| "#{line}\n" }.join
      end

      private

      def read_line(line)
        if line.start_with?(MAP_TAG)
          @local_lines << add_map(line)
          return
        end

        if HlsPlaylist.uri_line?(line)
          @local_lines << add_resource(SEGMENT_NAME_FORMAT, @segment_count, line.strip)
          @segment_count += 1
          return
        end

        note_tag(line)
        @local_lines << line
      end

      def note_tag(line)
        if line.start_with?("#EXT-X-KEY:")
          method = HlsPlaylist.attributes(line)["METHOD"]
          @encryption ||= method unless method == "NONE"
        elsif line.start_with?("#EXT-X-BYTERANGE")
          @byte_range = true
        elsif line.start_with?("#EXT-X-ENDLIST")
          @ended = true
        end
      end

      def add_map(line)
        uri = HlsPlaylist.attributes(line)["URI"]
        return line unless uri

        local_name = add_resource(INIT_NAME_FORMAT, @map_count, uri)
        @map_count += 1
        line.sub(%(URI="#{uri}"), %(URI="#{local_name}"))
      end

      def add_resource(format, index, uri)
        absolute = URI.join(@url, uri).to_s
        local_name = format(format, index, extension(absolute))
        @resources << Resource.new(absolute, local_name)
        local_name
      end

      def extension(url)
        ext = File.extname(URI(url).path.to_s)
        ext.match?(SAFE_EXTENSION) ? ext : DEFAULT_EXTENSION
      end
    end
  end
end
