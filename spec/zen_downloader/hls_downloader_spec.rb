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

  describe ZenDownloader::HlsDownloader::FfmpegLoudnessMeter do
    let(:meter) { described_class.new }

    it "prints the RMS level of each second of the local playlist's audio to stdout, discarding the output" do
      expect(meter.command("/t/local.m3u8")).to eq([
                                                     "ffmpeg", "-nostdin", "-hide_banner", "-nostats",
                                                     "-loglevel", "error",
                                                     "-protocol_whitelist", "file",
                                                     "-allowed_extensions", "ALL",
                                                     "-i", "/t/local.m3u8",
                                                     "-vn",
                                                     "-af", "aresample=8000,asetnsamples=n=8000:p=0," \
                                                            "astats=metadata=1:reset=1," \
                                                            "ametadata=print:key=lavfi.astats.Overall.RMS_level:file=-",
                                                     "-f", "null", "-"
                                                   ])
    end

    it "returns the levels ffmpeg printed" do
      stdout = "frame:0    pts:8       pts_time:0.001\nlavfi.astats.Overall.RMS_level=-30.5\n"
      allow(Open3).to receive(:capture3).and_return([stdout, "", instance_double(Process::Status, success?: true)])
      expect(meter.call("/t/local.m3u8")).to eq([-30.5])
      expect(Open3).to have_received(:capture3).with(*meter.command("/t/local.m3u8"))
    end

    it "raises ZenDownloader::Error when ffmpeg exits non-zero" do
      allow(Open3).to receive(:capture3)
        .and_return(["", "boom\n", instance_double(Process::Status, success?: false, exitstatus: 1)])
      expect { meter.call("/t/local.m3u8") }.to raise_error(ZenDownloader::Error, /exit code: 1.*boom/m)
    end

    describe ".parse" do
      it "reads one level per second, digital silence as -Infinity" do
        stdout = <<~OUT
          frame:0    pts:8       pts_time:0.001
          lavfi.astats.Overall.RMS_level=-inf
          frame:1    pts:8008    pts_time:1.001
          lavfi.astats.Overall.RMS_level=-56.517385
          frame:2    pts:16008   pts_time:2.001
          lavfi.astats.Overall.RMS_level=-21
        OUT
        expect(described_class.parse(stdout)).to eq([-Float::INFINITY, -56.517385, -21.0])
      end

      it "raises ZenDownloader::Error for output without levels" do
        expect { described_class.parse("") }.to raise_error(ZenDownloader::Error, /no loudness/)
      end

      it "raises ZenDownloader::Error for a level that is not a number" do
        expect { described_class.parse("lavfi.astats.Overall.RMS_level=nan\n") }
          .to raise_error(ZenDownloader::Error, /nan/)
      end
    end
  end

  describe "trimming lessons" do
    # 20 segments of 10 s: seg-0..seg-19 at 0, 10, ..., 190 s. With the
    # default 20 s lead-in, the local playlist is seg-2..seg-19 at 0..170 s.
    let(:lesson_media) do
      "#EXTM3U\n#EXT-X-TARGETDURATION:10\n" +
        20.times.map { |i| "#EXTINF:10.0,\nseg-#{i}.ts\n" }.join +
        "#EXT-X-ENDLIST\n"
    end
    let(:measured) { [] }
    let(:meter_calls) { [] }
    # Stands in for ffmpeg: records the playlist it was given.
    let(:meter) do
      lambda do |playlist_path|
        meter_calls << File.read(playlist_path)
        measured
      end
    end
    let(:trimming_downloader) do
      described_class.new(pool: pool, http: quiet_http.call, remuxer: remuxer, loudness_meter: meter,
                          tmp_root: tmp_root)
    end
    let(:speech) { -21.0 }
    let(:music) { -39.0 }
    let(:silence) { -Float::INFINITY }

    def trim(head_seconds: 20, quiet_stretches: true)
      described_class::Trim.new(head_seconds: head_seconds, quiet_stretches: quiet_stretches)
    end

    def levels(*parts)
      parts.flat_map { |level, seconds| [level] * seconds }
    end

    def remuxed_segments
      remux_calls.first[:playlist].lines.map(&:chomp).grep(/\Asegment_/)
    end

    def segments(range)
      range.map { |i| format("segment_%06d.ts", i) }
    end

    before do
      stub_request(:get, media_url).to_return(body: lesson_media)
      stub_request(:get, %r{/720p/seg-\d+\.ts}).to_return { |request| { body: request.uri.path[/seg-\d+/] } }
    end

    it "downloads movies exactly as before: no measurement and no result" do
      result = trimming_downloader.download(media_url, output_path)
      expect(result).to be_nil
      expect(meter_calls).to be_empty
      expect(remuxed_segments.size).to eq(20)
    end

    it "never fetches the segments inside the lead-in" do
      trimming_downloader.download(media_url, output_path, trim: trim(quiet_stretches: false))
      expect(a_request(:get, %r{/seg-[01]\.ts})).not_to have_been_made
      expect(remuxed_segments).to eq(segments(2..19))
    end

    it "reports progress over the segments actually fetched" do
      progress = []
      trimming_downloader.download(media_url, output_path, trim: trim(quiet_stretches: false)) { |f| progress << f }
      expect(progress).to eq((1..18).map { |done| done.fdiv(18) } + [1.0])
    end

    it "measures the head-trimmed playlist" do
      measured.replace(levels([speech, 180]))
      trimming_downloader.download(media_url, output_path, trim: trim)
      expect(meter_calls.first.lines.map(&:chomp).grep(/\Asegment_/).first).to eq("segment_000002.ts")
    end

    it "cuts the segments after a quiet stretch that runs to the end, keeping a short margin" do
      measured.replace(levels([speech, 157], [silence, 23]))
      result = trimming_downloader.download(media_url, output_path, trim: trim)

      expect(remuxed_segments).to eq(segments(2..17))
      expect(remux_calls.first[:playlist]).to end_with("segment_000017.ts\n#EXT-X-ENDLIST\n")
      expect(remux_calls.first[:playlist]).not_to include("DISCONTINUITY")
      expect(result.summary).to eq("trimmed 20 s of lead-in and 20 s of trailing silence")
      expect(File.read(output_path)).to eq("MP4")
    end

    it "cuts the whole segments inside a break in the middle and marks the jump" do
      measured.replace(levels([speech, 50], [music, 70], [speech, 60]))
      result = trimming_downloader.download(media_url, output_path, trim: trim)

      # Cut 52..118 s of the local playlist: the segments at 60..110 s.
      expect(remuxed_segments).to eq(segments(2..7) + segments(13..19))
      expect(remux_calls.first[:playlist]).to include("segment_000007.ts\n#EXT-X-DISCONTINUITY\n#EXTINF:10.0,\n" \
                                                      "segment_000013.ts\n")
      expect(a_request(:get, %r{/seg-8\.ts})).to have_been_made
      expect(result.summary).to eq("trimmed 20 s of lead-in and 50 s of breaks (1)")
    end

    it "cuts a break and the trailing silence together" do
      measured.replace(levels([speech, 50], [music, 70], [speech, 40], [silence, 20]))
      result = trimming_downloader.download(media_url, output_path, trim: trim)
      expect(remuxed_segments).to eq(segments(2..7) + segments(13..18))
      expect(result.summary).to eq("trimmed 20 s of lead-in, 50 s of breaks (1) and 10 s of trailing silence")
    end

    it "leaves a quiet stretch in the middle shorter than a break alone" do
      measured.replace(levels([speech, 50], [music, 59], [speech, 71]))
      result = trimming_downloader.download(media_url, output_path, trim: trim)
      expect(remuxed_segments.size).to eq(18)
      expect(result.summary).to eq("trimmed 20 s of lead-in")
    end

    it "keeps everything and warns when the cuts would leave less than half of the video" do
      measured.replace(levels([speech, 30], [silence, 150]))
      result = trimming_downloader.download(media_url, output_path, trim: trim)
      expect(remuxed_segments.size).to eq(18)
      expect([result.break_seconds, result.tail_seconds]).to eq([0, 0])
      expect(result.summary).to match(/\Atrimmed 20 s of lead-in; warning: .*140 s of 180 s.*more than half/)
    end

    it "still saves the video, cut only at the lead-in, when the measurement fails" do
      failing = described_class.new(pool: pool, http: quiet_http.call, remuxer: remuxer, tmp_root: tmp_root,
                                    loudness_meter: ->(_) { raise ZenDownloader::Error, "ffmpeg exit code: 1" })
      result = failing.download(media_url, output_path, trim: trim)
      expect(remuxed_segments.size).to eq(18)
      expect(File.read(output_path)).to eq("MP4")
      expect(result.summary).to match(/\Atrimmed 20 s of lead-in; warning: loudness measurement failed.*exit code: 1/)
    end

    it "does not measure when only the lead-in is trimmed" do
      trimming_downloader.download(media_url, output_path, trim: trim(quiet_stretches: false))
      expect(meter_calls).to be_empty
    end

    it "keeps the whole start when the offset is 0" do
      measured.replace(levels([speech, 188], [silence, 12]))
      result = trimming_downloader.download(media_url, output_path, trim: trim(head_seconds: 0))
      expect(remuxed_segments).to eq(segments(0..18))
      expect(result.summary).to eq("trimmed 10 s of trailing silence")
    end
  end

  describe ZenDownloader::HlsDownloader::TrimResult do
    def result(head: 0, breaks: 0, break_count: 0, tail: 0, warning: nil)
      described_class.new(head_seconds: head, break_seconds: breaks, break_count: break_count, tail_seconds: tail,
                          warning: warning)
    end

    it "says when nothing was trimmed" do
      expect(result.summary).to eq("nothing trimmed")
    end

    it "rounds to whole seconds" do
      expect(result(head: 600.0, tail: 152.6).summary).to eq("trimmed 600 s of lead-in and 153 s of trailing silence")
    end

    it "lists the lead-in, the breaks with their count and the trailing silence" do
      expect(result(head: 598, breaks: 625.5, break_count: 2, tail: 150).summary)
        .to eq("trimmed 598 s of lead-in, 626 s of breaks (2) and 150 s of trailing silence")
    end

    it "adds the warning" do
      expect(result(warning: "check the recording").summary).to eq("nothing trimmed; warning: check the recording")
    end
  end
end
