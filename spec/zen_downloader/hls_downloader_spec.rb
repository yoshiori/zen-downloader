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

  describe ZenDownloader::HlsDownloader::FfmpegSilenceDetector do
    let(:detector) { described_class.new }

    it "decodes only the audio of the local playlist through silencedetect, discarding the output" do
      expect(detector.command("/t/local.m3u8")).to eq([
                                                         "ffmpeg", "-hide_banner", "-nostats",
                                                         "-loglevel", "info",
                                                         "-protocol_whitelist", "file",
                                                         "-allowed_extensions", "ALL",
                                                         "-i", "/t/local.m3u8",
                                                         "-vn",
                                                         "-af", "silencedetect=noise=-50dB:d=10",
                                                         "-f", "null", "-"
                                                       ])
    end

    it "returns the silences ffmpeg printed" do
      allow(Open3).to receive(:capture3)
        .and_return(["", "[silencedetect @ 0x1] silence_start: 12.5\n", instance_double(Process::Status, success?: true)])
      expect(detector.call("/t/local.m3u8")).to eq([described_class::Silence.new(12.5, nil)])
      expect(Open3).to have_received(:capture3).with(*detector.command("/t/local.m3u8"))
    end

    it "raises ZenDownloader::Error when ffmpeg exits non-zero" do
      allow(Open3).to receive(:capture3)
        .and_return(["", "boom\n", instance_double(Process::Status, success?: false, exitstatus: 1)])
      expect { detector.call("/t/local.m3u8") }.to raise_error(ZenDownloader::Error, /exit code: 1.*boom/m)
    end

    describe ".parse" do
      it "pairs each silence_start with the following silence_end" do
        stderr = <<~LOG
          Input #0, hls, from 'local.m3u8':
          [silencedetect @ 0x55d0c0] silence_start: -0.0213
          [silencedetect @ 0x55d0c0] silence_end: 600.02 | silence_duration: 600.0413
          [silencedetect @ 0x55d0c0] silence_start: 3120.5
          [silencedetect @ 0x55d0c0] silence_end: 3285.5 | silence_duration: 165
          [silencedetect @ 0x55d0c0] silence_start: 6083.2
          [silencedetect @ 0x55d0c0] silence_end: 6240 | silence_duration: 156.8
          size=N/A time=01:44:00.00 bitrate=N/A speed= 512x
        LOG
        expect(described_class.parse(stderr).map(&:to_a)).to eq([[-0.0213, 600.02], [3120.5, 3285.5], [6083.2, 6240.0]])
      end

      it "leaves the end open for a silence that runs to the end of the input" do
        stderr = "[silencedetect @ 0x1] silence_start: 6083.2\n"
        expect(described_class.parse(stderr).map(&:to_a)).to eq([[6083.2, nil]])
      end

      it "returns no silences for output without silencedetect lines" do
        expect(described_class.parse("Input #0, hls\n")).to eq([])
      end

      it "raises ZenDownloader::Error for a silence_end without a silence_start" do
        expect { described_class.parse("[silencedetect @ 0x1] silence_end: 5 | silence_duration: 5\n") }
          .to raise_error(ZenDownloader::Error, /silence_end/)
      end

      it "raises ZenDownloader::Error for two silence_start lines in a row" do
        stderr = "[silencedetect @ 0x1] silence_start: 1\n[silencedetect @ 0x1] silence_start: 2\n"
        expect { described_class.parse(stderr) }.to raise_error(ZenDownloader::Error, /silence_start/)
      end

      it "raises ZenDownloader::Error for a value that is not a number" do
        expect { described_class.parse("[silencedetect @ 0x1] silence_start: nan\n") }
          .to raise_error(ZenDownloader::Error, /nan/)
      end
    end
  end

  describe "trimming lesson silence" do
    # 8 segments of 10 s: seg-0..seg-7 at 0, 10, ..., 70 s.
    let(:lesson_media) do
      "#EXTM3U\n#EXT-X-TARGETDURATION:10\n" +
        8.times.map { |i| "#EXTINF:10.0,\nseg-#{i}.ts\n" }.join +
        "#EXT-X-ENDLIST\n"
    end
    let(:detected) { [] }
    let(:detector_calls) { [] }
    # Stands in for ffmpeg silencedetect: records the playlist it was given.
    let(:detector) do
      lambda do |playlist_path|
        detector_calls << File.read(playlist_path)
        detected
      end
    end
    let(:trimming_downloader) do
      described_class.new(pool: pool, http: quiet_http.call, remuxer: remuxer, silence_detector: detector,
                          tmp_root: tmp_root)
    end
    let(:silence) { ZenDownloader::HlsDownloader::FfmpegSilenceDetector::Silence }

    def trim(head_seconds: 20, trailing_silence: true)
      described_class::Trim.new(head_seconds: head_seconds, trailing_silence: trailing_silence)
    end

    def remuxed_segments
      remux_calls.first[:playlist].lines.map(&:chomp).grep(/\Asegment_/)
    end

    before do
      stub_request(:get, media_url).to_return(body: lesson_media)
      stub_request(:get, %r{/720p/seg-\d+\.ts}).to_return { |request| { body: request.uri.path[/seg-\d+/] } }
    end

    it "downloads movies exactly as before: no detection and no result" do
      result = trimming_downloader.download(media_url, output_path)
      expect(result).to be_nil
      expect(detector_calls).to be_empty
      expect(remuxed_segments.size).to eq(8)
    end

    it "never fetches the segments inside the lead-in" do
      trimming_downloader.download(media_url, output_path, trim: trim(trailing_silence: false))
      expect(a_request(:get, %r{/seg-[01]\.ts})).not_to have_been_made
      expect(remuxed_segments.first).to eq("segment_000002.ts")
      expect(remuxed_segments.size).to eq(6)
    end

    it "reports progress over the segments actually fetched" do
      progress = []
      trimming_downloader.download(media_url, output_path, trim: trim(trailing_silence: false)) { |f| progress << f }
      expect(progress).to eq((1..6).map { |done| done.fdiv(6) } + [1.0])
    end

    it "cuts the segments after a silence that runs to the end, keeping a short margin" do
      detected.replace([silence.new(5.0, 12.0), silence.new(38.5, 60.0)])
      result = trimming_downloader.download(media_url, output_path, trim: trim)

      expect(detector_calls.first.lines.map(&:chomp).grep(/\Asegment_/).first).to eq("segment_000002.ts")
      expect(remuxed_segments).to eq(%w[segment_000002.ts segment_000003.ts segment_000004.ts segment_000005.ts
                                        segment_000006.ts])
      expect(remux_calls.first[:playlist]).to end_with("#EXT-X-ENDLIST\n")
      expect(result.summary).to eq("trimmed 20 s of lead-in and 10 s of trailing silence")
      expect(File.read(output_path)).to eq("MP4")
    end

    it "treats a silence without an end as running to the end" do
      detected.replace([silence.new(38.5, nil)])
      result = trimming_downloader.download(media_url, output_path, trim: trim)
      expect(remuxed_segments.size).to eq(5)
      expect(result.tail_seconds).to eq(10)
    end

    it "accepts a silence end slightly before the playlist's nominal end" do
      detected.replace([silence.new(38.5, 59.0)])
      trimming_downloader.download(media_url, output_path, trim: trim)
      expect(remuxed_segments.size).to eq(5)
    end

    it "leaves a silence in the middle (a break) alone" do
      detected.replace([silence.new(10.0, 30.0)])
      result = trimming_downloader.download(media_url, output_path, trim: trim)
      expect(remuxed_segments.size).to eq(6)
      expect(result.summary).to eq("trimmed 20 s of lead-in")
    end

    it "ignores a trailing silence shorter than the minimum" do
      detected.replace([silence.new(52.0, 60.0)])
      trimming_downloader.download(media_url, output_path, trim: trim)
      expect(remuxed_segments.size).to eq(6)
    end

    it "keeps everything and warns when the cut would leave less than half of the video" do
      detected.replace([silence.new(20.0, 60.0)])
      result = trimming_downloader.download(media_url, output_path, trim: trim)
      expect(remuxed_segments.size).to eq(6)
      expect(result.tail_seconds).to eq(0)
      expect(result.summary).to match(/\Atrimmed 20 s of lead-in; warning: .*20 s of 60 s.*more than half/)
    end

    it "still saves the video, uncut at the end, when the detection fails" do
      failing = described_class.new(pool: pool, http: quiet_http.call, remuxer: remuxer, tmp_root: tmp_root,
                                    silence_detector: ->(_) { raise ZenDownloader::Error, "ffmpeg exit code: 1" })
      result = failing.download(media_url, output_path, trim: trim)
      expect(remuxed_segments.size).to eq(6)
      expect(File.read(output_path)).to eq("MP4")
      expect(result.summary).to match(/warning: silence detection failed.*ffmpeg exit code: 1/)
    end

    it "does not run the detection when only the lead-in is trimmed" do
      trimming_downloader.download(media_url, output_path, trim: trim(trailing_silence: false))
      expect(detector_calls).to be_empty
    end

    it "keeps the whole start when the offset is 0" do
      detected.replace([silence.new(58.5, nil)])
      result = trimming_downloader.download(media_url, output_path, trim: trim(head_seconds: 0))
      expect(remuxed_segments.first).to eq("segment_000000.ts")
      expect(remuxed_segments.size).to eq(7)
      expect(result.summary).to eq("trimmed 10 s of trailing silence")
    end
  end

  describe ZenDownloader::HlsDownloader::TrimResult do
    it "says when nothing was trimmed" do
      expect(described_class.new(head_seconds: 0, tail_seconds: 0, warning: nil).summary).to eq("nothing trimmed")
    end

    it "rounds to whole seconds" do
      expect(described_class.new(head_seconds: 600.0, tail_seconds: 152.6, warning: nil).summary)
        .to eq("trimmed 600 s of lead-in and 153 s of trailing silence")
    end
  end
end
