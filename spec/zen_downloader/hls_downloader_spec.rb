# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe ZenDownloader::HlsDownloader do
  let(:master_url) { "https://cdn.example.com/vod/abc/master.m3u8?token=t1" }
  let(:media_url) { "https://cdn.example.com/vod/abc/720p/index.m3u8?token=t1" }
  let(:quiet_http) { -> { ZenDownloader::SegmentHttp.new(sleeper: ->(_) {}) } }
  let(:pool) { ZenDownloader::SegmentPool.new(size: 3, http_factory: quiet_http) }
  let(:remux_calls) { [] }
  # Stands in for ffmpeg: records what it was given and writes an output file.
  let(:remuxer) do
    lambda do |playlist_path, output_path|
      dir = File.dirname(playlist_path)
      remux_calls << { playlist: File.read(playlist_path),
                       files: Dir.children(dir).sort.to_h { |name| [name, File.binread(File.join(dir, name))] },
                       output: output_path }
      File.write(output_path, "MP4")
    end
  end
  let(:tmp_root) { Dir.mktmpdir }
  let(:out_dir) { Dir.mktmpdir }
  let(:output_path) { File.join(out_dir, "01_講義.mp4") }

  let(:downloader) do
    described_class.new(pool: pool, http: quiet_http.call, remuxer: remuxer, tmp_root: tmp_root)
  end

  let(:master) do
    <<~M3U8
      #EXTM3U
      #EXT-X-STREAM-INF:BANDWIDTH=1238058,RESOLUTION=480x270
      270p/index.m3u8?token=t1
      #EXT-X-STREAM-INF:BANDWIDTH=4364755,RESOLUTION=1280x720
      720p/index.m3u8?token=t1
      #EXT-X-STREAM-INF:BANDWIDTH=1678289,RESOLUTION=640x360
      360p/index.m3u8?token=t1
    M3U8
  end

  let(:media) do
    <<~M3U8
      #EXTM3U
      #EXT-X-TARGETDURATION:3
      #EXT-X-MEDIA-SEQUENCE:0
      #EXTINF:3.0,
      seg-0.ts?token=t1
      #EXTINF:3.0,
      seg-1.ts?token=t1
      #EXTINF:1.5,
      https://other.example.com/seg-2.ts
      #EXT-X-ENDLIST
    M3U8
  end

  def stub_segments
    stub_request(:get, "https://cdn.example.com/vod/abc/720p/seg-0.ts?token=t1").to_return(body: "S0")
    stub_request(:get, "https://cdn.example.com/vod/abc/720p/seg-1.ts?token=t1").to_return(body: "S1")
    stub_request(:get, "https://other.example.com/seg-2.ts").to_return(body: "S2")
  end

  after do
    pool.shutdown
    FileUtils.rm_rf([tmp_root, out_dir])
  end

  context "with a master playlist" do
    before do
      stub_request(:get, master_url).to_return(body: master)
      stub_request(:get, media_url).to_return(body: media)
      stub_segments
    end

    it "fetches the highest-bandwidth variant and remuxes its segments into the output file" do
      downloader.download(master_url, output_path)

      expect(a_request(:get, "https://cdn.example.com/vod/abc/270p/index.m3u8?token=t1")).not_to have_been_made
      expect(remux_calls.size).to eq(1)
      expect(remux_calls.first[:files]).to include("segment_000000.ts" => "S0", "segment_000001.ts" => "S1",
                                                   "segment_000002.ts" => "S2")
      expect(File.read(output_path)).to eq("MP4")
    end

    it "gives ffmpeg a local playlist that keeps the timing tags" do
      downloader.download(master_url, output_path)
      expect(remux_calls.first[:playlist]).to eq(<<~M3U8)
        #EXTM3U
        #EXT-X-TARGETDURATION:3
        #EXT-X-MEDIA-SEQUENCE:0
        #EXTINF:3.0,
        segment_000000.ts
        #EXTINF:3.0,
        segment_000001.ts
        #EXTINF:1.5,
        segment_000002.ts
        #EXT-X-ENDLIST
      M3U8
    end

    it "remuxes to an ASCII temp path and only then moves to the real file name" do
      downloader.download(master_url, output_path)
      expect(remux_calls.first[:output]).to be_ascii_only
      expect(remux_calls.first[:output]).not_to eq(output_path)
    end

    it "reports progress per segment and finishes at 1.0" do
      progress = []
      downloader.download(master_url, output_path) { |fraction| progress << fraction }
      expect(progress).to eq([1 / 3r, 2 / 3r, 1r].map(&:to_f) + [1.0])
    end

    it "removes its temp directory" do
      downloader.download(master_url, output_path)
      expect(Dir.children(tmp_root)).to be_empty
    end
  end

  it "accepts a URL that is directly a media playlist" do
    stub_request(:get, media_url).to_return(body: media)
    stub_segments
    downloader.download(media_url, output_path)
    expect(remux_calls.size).to eq(1)
  end

  it "fetches the EXT-X-MAP init segment and points the local playlist at it" do
    stub_request(:get, media_url).to_return(body: <<~M3U8)
      #EXTM3U
      #EXT-X-MAP:URI="init.mp4"
      #EXTINF:3.0,
      seg-0.m4s
      #EXT-X-ENDLIST
    M3U8
    stub_request(:get, "https://cdn.example.com/vod/abc/720p/init.mp4").to_return(body: "INIT")
    stub_request(:get, "https://cdn.example.com/vod/abc/720p/seg-0.m4s").to_return(body: "S0")

    downloader.download(media_url, output_path)
    expect(remux_calls.first[:files]).to include("init_0.mp4" => "INIT", "segment_000000.m4s" => "S0")
    expect(remux_calls.first[:playlist]).to include(%(#EXT-X-MAP:URI="init_0.mp4"))
  end

  it "retries a failed segment and then succeeds" do
    stub_request(:get, media_url).to_return(body: media)
    stub_segments
    stub_request(:get, "https://other.example.com/seg-2.ts").to_return({ status: 500 }, { body: "S2" })

    downloader.download(media_url, output_path)
    expect(remux_calls.first[:files]).to include("segment_000002.ts" => "S2")
  end

  context "when a segment keeps failing" do
    before do
      stub_request(:get, media_url).to_return(body: media)
      stub_segments
      stub_request(:get, "https://other.example.com/seg-2.ts").to_return(status: 500)
    end

    it "raises ZenDownloader::Error without running ffmpeg or writing the output" do
      expect { downloader.download(media_url, output_path) }
        .to raise_error(ZenDownloader::Error, %r{other.example.com/seg-2.ts.*next run}m)
      expect(remux_calls).to be_empty
      expect(File.exist?(output_path)).to be(false)
    end

    it "removes its temp directory" do
      expect { downloader.download(media_url, output_path) }.to raise_error(ZenDownloader::Error)
      expect(Dir.children(tmp_root)).to be_empty
    end
  end

  it "raises ZenDownloader::Error (not a fallback) when the playlist cannot be fetched" do
    stub_request(:get, media_url).to_return(status: 503)
    expect { downloader.download(media_url, output_path) }
      .to raise_error(ZenDownloader::Error) { |e| expect(e).not_to be_a(described_class::UnsupportedPlaylist) }
  end

  it "raises ZenDownloader::Error when ffmpeg fails, leaving no output and no temp files" do
    stub_request(:get, media_url).to_return(body: media)
    stub_segments
    failing = described_class.new(pool: pool, http: quiet_http.call, tmp_root: tmp_root,
                                  remuxer: ->(_, _) { raise ZenDownloader::Error, "ffmpeg failed (exit code: 1)" })
    expect { failing.download(media_url, output_path) }.to raise_error(ZenDownloader::Error, /ffmpeg failed/)
    expect(File.exist?(output_path)).to be(false)
    expect(Dir.children(tmp_root)).to be_empty
  end

  describe "playlists it leaves to the direct ffmpeg download" do
    def expect_unsupported(text, reason)
      stub_request(:get, media_url).to_return(body: text)
      expect { downloader.download(media_url, output_path) }
        .to raise_error(described_class::UnsupportedPlaylist, reason)
      expect(remux_calls).to be_empty
      expect(a_request(:get, /seg/)).not_to have_been_made
    end

    it "encrypted segments" do
      expect_unsupported(%(#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="k"\n#EXTINF:1,\nseg-0.ts\n#EXT-X-ENDLIST\n),
                         /encrypted/)
    end

    it "byte ranges" do
      expect_unsupported("#EXTM3U\n#EXTINF:1,\n#EXT-X-BYTERANGE:10@0\nseg-0.ts\n#EXT-X-ENDLIST\n", /BYTERANGE/)
    end

    it "an unfinished playlist" do
      expect_unsupported("#EXTM3U\n#EXTINF:1,\nseg-0.ts\n", /ENDLIST/)
    end

    it "a playlist without segments" do
      expect_unsupported("#EXTM3U\n#EXT-X-ENDLIST\n", /no segments/)
    end

    it "something that is not a playlist" do
      expect_unsupported("<html></html>", /not an HLS playlist/)
    end

    it "a master playlist whose best variant is unsupported" do
      stub_request(:get, master_url).to_return(body: master)
      stub_request(:get, media_url).to_return(body: "#EXTM3U\n#EXTINF:1,\nseg-0.ts\n")
      expect { downloader.download(master_url, output_path) }
        .to raise_error(described_class::UnsupportedPlaylist, /ENDLIST/)
    end
  end

  describe ZenDownloader::HlsDownloader::FfmpegRemuxer do
    it "remuxes a local playlist with stream copy and the same output flags as the direct download" do
      expect(described_class.new.command("/t/local.m3u8", "/t/out.mp4")).to eq([
                                                                                  "ffmpeg",
                                                                                  "-protocol_whitelist", "file",
                                                                                  "-allowed_extensions", "ALL",
                                                                                  "-i", "/t/local.m3u8",
                                                                                  "-c", "copy",
                                                                                  "-bsf:a", "aac_adtstoasc",
                                                                                  "-y",
                                                                                  "-loglevel", "error",
                                                                                  "/t/out.mp4"
                                                                                ])
    end

    it "raises ZenDownloader::Error when ffmpeg exits non-zero" do
      remuxer = described_class.new
      allow(remuxer).to receive(:system).and_return(false)
      allow(remuxer).to receive(:last_exit_code).and_return(1)
      expect { remuxer.call("/t/local.m3u8", "/t/out.mp4") }
        .to raise_error(ZenDownloader::Error, /ffmpeg failed.*exit code: 1/)
    end
  end
end
