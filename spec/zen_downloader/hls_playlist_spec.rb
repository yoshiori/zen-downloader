# frozen_string_literal: true

require "spec_helper"

RSpec.describe ZenDownloader::HlsPlaylist do
  let(:base_url) { "https://cdn.example.com/vod/abc/index.m3u8?token=t1" }

  describe ".parse with a master playlist" do
    # The real service lists the lowest variant first.
    let(:master) do
      <<~M3U8
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-STREAM-INF:BANDWIDTH=1238058,RESOLUTION=480x270,CODECS="avc1.4d401e,mp4a.40.2"
        270p/index.m3u8?token=t1
        #EXT-X-STREAM-INF:BANDWIDTH=1678289,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2"
        360p/index.m3u8?token=t1
        #EXT-X-STREAM-INF:BANDWIDTH=4364755,RESOLUTION=1280x720,CODECS="avc1.4d401f,mp4a.40.2"
        https://other.example.com/720p/index.m3u8
      M3U8
    end

    it "is a master playlist" do
      expect(described_class.parse(master, base_url)).to be_master
    end

    it "chooses the highest-bandwidth variant, not the first one" do
      playlist = described_class.parse(master, base_url)
      expect(playlist.best_variant_url).to eq("https://other.example.com/720p/index.m3u8")
    end

    it "resolves a relative variant URI against the master URL" do
      text = <<~M3U8
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=900000
        hi/index.m3u8?token=t1
        #EXT-X-STREAM-INF:BANDWIDTH=100
        lo/index.m3u8
      M3U8
      expect(described_class.parse(text, base_url).best_variant_url)
        .to eq("https://cdn.example.com/vod/abc/hi/index.m3u8?token=t1")
    end

    it "is unsupported when it has alternate renditions with their own playlists (e.g. separate audio)" do
      text = <<~M3U8
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="ja",URI="audio/index.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=900000,AUDIO="aud"
        hi/index.m3u8
      M3U8
      expect(described_class.parse(text, base_url).unsupported_reason).to match(/rendition/)
    end
  end

  describe ".parse with a media playlist" do
    let(:media) do
      <<~M3U8
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:7
        #EXTINF:3.003,
        seg-0.ts?token=t1
        #EXTINF:3.003,
        /root/seg-1.ts
        #EXTINF:2.5,
        https://other.example.com/seg-2.ts?a=1&b=2
        #EXT-X-ENDLIST
      M3U8
    end

    it "is not a master playlist" do
      expect(described_class.parse(media, base_url)).not_to be_master
    end

    it "resolves relative, root-relative and absolute segment URIs, keeping query strings" do
      urls = described_class.parse(media, base_url).resources.map(&:url)
      expect(urls).to eq([
                           "https://cdn.example.com/vod/abc/seg-0.ts?token=t1",
                           "https://cdn.example.com/root/seg-1.ts",
                           "https://other.example.com/seg-2.ts?a=1&b=2"
                         ])
    end

    it "is supported" do
      expect(described_class.parse(media, base_url).unsupported_reason).to be_nil
    end

    it "names local files by position with the segment's extension" do
      names = described_class.parse(media, base_url).resources.map(&:local_name)
      expect(names).to eq(%w[segment_000000.ts segment_000001.ts segment_000002.ts])
    end

    it "renders a local playlist that keeps the tags and points at the local files" do
      expect(described_class.parse(media, base_url).to_local).to eq(<<~M3U8)
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:7
        #EXTINF:3.003,
        segment_000000.ts
        #EXTINF:3.003,
        segment_000001.ts
        #EXTINF:2.5,
        segment_000002.ts
        #EXT-X-ENDLIST
      M3U8
    end

    it "downloads the EXT-X-MAP init segment first and points the local playlist at it" do
      text = <<~M3U8
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-MAP:URI="init.mp4?token=t1"
        #EXTINF:4.0,
        seg-0.m4s
        #EXT-X-ENDLIST
      M3U8
      playlist = described_class.parse(text, base_url)
      expect(playlist.resources.map { |r| [r.url, r.local_name] }).to eq([
                                                                            ["https://cdn.example.com/vod/abc/init.mp4?token=t1", "init_0.mp4"],
                                                                            ["https://cdn.example.com/vod/abc/seg-0.m4s", "segment_000000.m4s"]
                                                                          ])
      expect(playlist.to_local).to include(%(#EXT-X-MAP:URI="init_0.mp4"\n))
    end

    it "keeps other attributes of EXT-X-MAP" do
      text = <<~M3U8
        #EXTM3U
        #EXT-X-MAP:URI="init.mp4",BYTERANGE="10@0"
        #EXTINF:4.0,
        seg-0.m4s
        #EXT-X-ENDLIST
      M3U8
      expect(described_class.parse(text, base_url).to_local).to include(%(#EXT-X-MAP:URI="init_0.mp4",BYTERANGE="10@0"))
    end

    it "falls back to .ts for a segment without a usable extension" do
      text = "#EXTM3U\n#EXTINF:1,\nsegment?id=1\n#EXT-X-ENDLIST\n"
      expect(described_class.parse(text, base_url).resources.map(&:local_name)).to eq(["segment_000000.ts"])
    end

    it "accepts CRLF line endings" do
      text = "#EXTM3U\r\n#EXTINF:1,\r\nseg-0.ts\r\n#EXT-X-ENDLIST\r\n"
      expect(described_class.parse(text, base_url).resources.map(&:url))
        .to eq(["https://cdn.example.com/vod/abc/seg-0.ts"])
    end
  end

  describe "trimming a media playlist" do
    let(:text) do
      <<~M3U8
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:3
        #EXT-X-MEDIA-SEQUENCE:0
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:3.0,
        seg-0.ts
        #EXTINF:3.0,
        seg-1.ts
        #EXT-X-DISCONTINUITY
        #EXT-X-PROGRAM-DATE-TIME:2026-05-01T10:00:06Z
        #EXTINF:3.0,title
        seg-2.ts
        #EXTINF:1.5,
        seg-3.ts
        #EXT-X-ENDLIST
      M3U8
    end
    let(:playlist) { described_class.parse(text, base_url) }

    def local_names(playlist)
      playlist.resources.map(&:local_name)
    end

    it "knows its total duration from #EXTINF" do
      expect(playlist.duration).to eq(10.5)
    end

    it "sums fractional durations exactly" do
      text = "#EXTM3U\n" + ("#EXTINF:0.1,\nseg.ts\n" * 3) + "#EXT-X-ENDLIST\n"
      expect(described_class.parse(text, base_url).drop_leading(0.2).duration).to eq(0.1)
    end

    it "keeps #EXT-X-DISCONTINUITY-SEQUENCE as a header tag" do
      text = "#EXTM3U\n#EXT-X-DISCONTINUITY-SEQUENCE:2\n#EXTINF:1,\na.ts\n#EXTINF:1,\nb.ts\n#EXT-X-ENDLIST\n"
      expect(described_class.parse(text, base_url).drop_leading(1).to_local)
        .to eq("#EXTM3U\n#EXT-X-DISCONTINUITY-SEQUENCE:2\n#EXTINF:1,\nsegment_000001.ts\n#EXT-X-ENDLIST\n")
    end

    describe "#drop_within: what a copy keeps" do
      it "keeps the other segments, the init map and the header and end tags" do
        kept = playlist.drop_within([0..3, 9..10.5])
        expect(local_names(kept)).to eq(%w[init_0.mp4 segment_000001.ts segment_000002.ts])
        expect(kept.resources.map(&:url)).to include("https://cdn.example.com/vod/abc/seg-2.ts")
        expect(kept.to_local).to eq(<<~M3U8)
          #EXTM3U
          #EXT-X-VERSION:3
          #EXT-X-TARGETDURATION:3
          #EXT-X-MEDIA-SEQUENCE:0
          #EXT-X-MAP:URI="init_0.mp4"
          #EXTINF:3.0,
          segment_000001.ts
          #EXT-X-DISCONTINUITY
          #EXT-X-PROGRAM-DATE-TIME:2026-05-01T10:00:06Z
          #EXTINF:3.0,title
          segment_000002.ts
          #EXT-X-ENDLIST
        M3U8
        expect(kept.duration).to eq(6.0)
      end

      it "drops the per-segment tags of a dropped segment" do
        kept = playlist.drop_within([0..9])
        expect(kept.to_local).not_to include("DISCONTINUITY")
        expect(kept.to_local).not_to include("PROGRAM-DATE-TIME")
      end

      it "leaves the original playlist unchanged" do
        playlist.drop_within([0..3])
        expect(local_names(playlist).size).to eq(5)
        expect(playlist.duration).to eq(10.5)
      end
    end

    describe "#drop_leading" do
      it "drops the segments that end within the given seconds" do
        expect(local_names(playlist.drop_leading(6))).to eq(%w[init_0.mp4 segment_000002.ts segment_000003.ts])
      end

      it "keeps a segment that is only partly within the given seconds" do
        expect(local_names(playlist.drop_leading(5.9))).to eq(%w[init_0.mp4 segment_000001.ts segment_000002.ts
                                                                  segment_000003.ts])
      end

      it "drops nothing for 0 seconds" do
        expect(playlist.drop_leading(0).to_local).to eq(playlist.to_local)
      end

      it "drops nothing when every segment would be dropped" do
        expect(playlist.drop_leading(10.5).to_local).to eq(playlist.to_local)
        expect(playlist.drop_leading(600).duration).to eq(10.5)
      end
    end

    describe "#drop_within: which segments and gaps" do
      it "drops only the segments lying entirely within one of the intervals" do
        expect(local_names(playlist.drop_within([2..7]))).to eq(%w[init_0.mp4 segment_000000.ts segment_000002.ts
                                                                   segment_000003.ts])
        expect(local_names(playlist.drop_within([3..6, 9..10.5]))).to eq(%w[init_0.mp4 segment_000000.ts
                                                                            segment_000002.ts])
      end

      it "marks the first segment after a dropped stretch in the middle as a discontinuity" do
        kept = playlist.drop_within([6..9])
        expect(kept.to_local).to eq(<<~M3U8)
          #EXTM3U
          #EXT-X-VERSION:3
          #EXT-X-TARGETDURATION:3
          #EXT-X-MEDIA-SEQUENCE:0
          #EXT-X-MAP:URI="init_0.mp4"
          #EXTINF:3.0,
          segment_000000.ts
          #EXTINF:3.0,
          segment_000001.ts
          #EXT-X-DISCONTINUITY
          #EXTINF:1.5,
          segment_000003.ts
          #EXT-X-ENDLIST
        M3U8
        expect(kept.duration).to eq(7.5)
        expect(local_names(kept)).to eq(%w[init_0.mp4 segment_000000.ts segment_000001.ts segment_000003.ts])
      end

      it "does not mark a discontinuity twice where the source already has one" do
        local = playlist.drop_within([3..6]).to_local
        expect(local.scan("#EXT-X-DISCONTINUITY").size).to eq(1)
        expect(local).to include("segment_000000.ts\n#EXT-X-DISCONTINUITY\n#EXT-X-PROGRAM-DATE-TIME")
      end

      it "marks no discontinuity for dropped segments at the start or the end" do
        text = "#EXTM3U\n" + 4.times.map { |i| "#EXTINF:3.0,\nseg-#{i}.ts\n" }.join + "#EXT-X-ENDLIST\n"
        plain = described_class.parse(text, base_url)
        expect(plain.drop_within([0..3, 9..Float::INFINITY]).to_local)
          .to eq("#EXTM3U\n#EXTINF:3.0,\nsegment_000001.ts\n#EXTINF:3.0,\nsegment_000002.ts\n#EXT-X-ENDLIST\n")
      end

      it "marks each gap once when there are several" do
        text = "#EXTM3U\n" + 5.times.map { |i| "#EXTINF:3.0,\nseg-#{i}.ts\n" }.join + "#EXT-X-ENDLIST\n"
        kept = described_class.parse(text, base_url).drop_within([3..6, 9..12])
        expect(kept.to_local.lines.map(&:chomp).grep(/DISCONTINUITY|segment_/))
          .to eq(%w[segment_000000.ts #EXT-X-DISCONTINUITY segment_000002.ts #EXT-X-DISCONTINUITY segment_000004.ts])
      end

      it "counts time from the start of an already head-trimmed playlist" do
        expect(local_names(playlist.drop_leading(3).drop_within([3..Float::INFINITY])))
          .to eq(%w[init_0.mp4 segment_000001.ts])
      end

      it "keeps everything rather than nothing" do
        expect(playlist.drop_within([0..Float::INFINITY]).to_local).to eq(playlist.to_local)
      end

      it "keeps everything for no intervals" do
        expect(playlist.drop_within([]).to_local).to eq(playlist.to_local)
      end
    end
  end

  describe "#unsupported_reason of a media playlist" do
    def reason(text)
      described_class.parse(text, base_url).unsupported_reason
    end

    it "is nil for EXT-X-KEY with METHOD=NONE" do
      expect(reason("#EXTM3U\n#EXT-X-KEY:METHOD=NONE\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST\n")).to be_nil
    end

    it "reports encryption" do
      text = %(#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST\n)
      expect(reason(text)).to match(/encrypted.*AES-128/)
    end

    it "reports byte-range segments" do
      expect(reason("#EXTM3U\n#EXTINF:1,\n#EXT-X-BYTERANGE:100@0\na.ts\n#EXT-X-ENDLIST\n")).to match(/BYTERANGE/)
    end

    it "reports a playlist without EXT-X-ENDLIST (live or unfinished)" do
      expect(reason("#EXTM3U\n#EXTINF:1,\na.ts\n")).to match(/ENDLIST/)
    end

    it "reports a playlist without segments" do
      expect(reason("#EXTM3U\n#EXT-X-ENDLIST\n")).to match(/no segments/)
    end

    it "reports text that is not an HLS playlist" do
      expect(reason("<html>denied</html>")).to match(/not an HLS playlist/)
    end
  end
end
