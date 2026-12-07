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
