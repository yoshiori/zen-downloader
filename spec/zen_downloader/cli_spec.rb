# frozen_string_literal: true

require "spec_helper"

RSpec.describe ZenDownloader::CLI do
  let(:cli) { described_class.new }

  describe "#parse_url (private)" do
    it "parses chapter URL correctly" do
      result = cli.send(:parse_url, "https://www.nnn.ed.nico/courses/1234/chapters/5678")
      expect(result).to eq({ type: :chapter, course_id: "1234", chapter_id: "5678" })
    end

    it "parses course URL correctly" do
      result = cli.send(:parse_url, "https://www.nnn.ed.nico/courses/1234")
      expect(result).to eq({ type: :course, course_id: "1234" })
    end

    it "parses course URL with trailing slash" do
      result = cli.send(:parse_url, "https://www.nnn.ed.nico/courses/1234/")
      expect(result).to eq({ type: :course, course_id: "1234" })
    end

    it "raises error for invalid URL" do
      expect { cli.send(:parse_url, "https://example.com/invalid") }
        .to raise_error(ZenDownloader::Error, /Invalid URL/)
    end

    it "prefers chapter URL when both patterns could match" do
      result = cli.send(:parse_url, "https://www.nnn.ed.nico/courses/1234/chapters/5678")
      expect(result[:type]).to eq(:chapter)
    end
  end

  describe "download options" do
    let(:download_options) { described_class.commands["download"].options }

    it "downloads reference materials by default (opt-out via --no-references)" do
      expect(download_options[:references].default).to be(true)
    end

    it "does not restrict to references only by default" do
      expect(download_options[:references_only].default).to be(false)
    end

    it "saves confirmation exercises by default (opt-out via --no-exercises)" do
      expect(download_options[:exercises].default).to be(true)
    end

    it "trims lesson silence by default (opt-out via --no-trim-lessons) in download and sync" do
      expect(download_options[:trim_lessons].default).to be(true)
      expect(described_class.commands["sync"].options[:trim_lessons].default).to be(true)
    end
  end

  # Later sections of a chapter stay locked until the earlier ones are done;
  # one locked section must not abort the whole download.
  describe "locked sections" do
    let(:client) { instance_double(ZenDownloader::Client) }
    let(:chapter) do
      ZenDownloader::Chapter.new(
        { "chapter" => { "id" => "ch", "title" => "Ch", "sections" => [
          { "id" => "m1", "title" => "Open", "resource_type" => "movie" },
          { "id" => "m2", "title" => "Locked", "resource_type" => "movie" }
        ] } },
        "c"
      )
    end
    let(:open_section) { chapter.sections[0] }
    let(:locked_section) { chapter.sections[1] }
    let(:result) { ZenDownloader::ChapterDownloadResult.new(chapter_id: "ch", chapter_title: "Ch") }

    it "skips a locked video and keeps going" do
      allow(client).to receive(:fetch_movie_info).with("c", "ch", "m1")
        .and_return(instance_double(ZenDownloader::MovieInfo, hls_url: nil))
      allow(client).to receive(:fetch_movie_info).with("c", "ch", "m2")
        .and_raise(ZenDownloader::SectionLockedError, "locked")

      expect { cli.send(:download_videos, client, chapter, Dir.tmpdir, 1, result) }
        .to output(/Locked - Not unlocked yet, skipping/).to_stdout
      expect(result.issues.map { |i| [i.kind, i.section_title] })
        .to eq([[:no_hls_url, "Open"], [:locked, "Locked"]])
    end

    it "skips a locked section when collecting reference materials" do
      allow(client).to receive(:fetch_section_references).with("c", "ch", open_section).and_return([])
      allow(client).to receive(:fetch_section_references).with("c", "ch", locked_section)
        .and_raise(ZenDownloader::SectionLockedError, "locked")

      expect { cli.send(:download_references, client, "c", "ch", chapter, Dir.tmpdir, result) }
        .to output(/Locked - Not unlocked yet, skipping/).to_stdout
      expect(result.issues.map { |i| [i.kind, i.section_title] }).to eq([[:locked, "Locked"]])
    end

    # Writing an empty file would make later runs skip it as "already exists"
    # even after the exercise is unlocked and answered.
    it "does not save an exercise whose page has no content" do
      exercise_chapter = ZenDownloader::Chapter.new(
        { "chapter" => { "id" => "ch", "title" => "Ch", "sections" => [
          { "id" => "e1", "title" => "Quiz", "resource_type" => "exercise" }
        ] } },
        "c"
      )
      allow(client).to receive(:fetch_exercise)
        .and_return(instance_double(ZenDownloader::Exercise, empty?: true))

      Dir.mktmpdir do |dir|
        expect { cli.send(:download_exercises, client, exercise_chapter, dir, result) }
          .to output(/Quiz - No content yet/).to_stdout
        expect(Dir.children(dir)).to be_empty
      end
      expect(result.issues.map { |i| [i.kind, i.section_title] }).to eq([[:exercise_no_content, "Quiz"]])
    end
  end

# A passed chapter's exercise the service has closed (content_available:
# false) will never be served again, so it is skipped instead of failing.
describe "exercises the service no longer serves" do
  let(:client) { instance_double(ZenDownloader::Client) }
  let(:result) { ZenDownloader::ChapterDownloadResult.new(chapter_id: "ch", chapter_title: "Ch") }
  let(:chapter) do
    ZenDownloader::Chapter.new(
      { "chapter" => { "id" => "ch", "title" => "Ch", "sections" => [
        { "id" => "e1", "title" => "Quiz", "resource_type" => "exercise", "content_available" => false }
      ] } },
      "c"
    )
  end

  before { allow(client).to receive(:fetch_exercise) }

  it "skips it without opening the page and without an issue" do
    Dir.mktmpdir do |dir|
      expect { cli.send(:download_exercises, client, chapter, dir, result) }
        .to output("Saving confirmation exercises as JSON...\n" \
                   "[1/1] Quiz - No longer served by ZEN (content_available: false), skipping...\n").to_stdout
      expect(Dir.children(dir)).to be_empty
    end
    expect(client).not_to have_received(:fetch_exercise)
    expect(result).to be_complete
  end

  it "keeps an already saved file as before" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "01_Quiz_確認テスト.json"), "{}")
      expect { cli.send(:download_exercises, client, chapter, dir, result) }
        .to output(/01_Quiz_確認テスト.json already exists, skipping/).to_stdout
    end
  end
end

  # Archived live lessons are downloaded like movies; their HLS URL comes from
  # the lesson API instead of the movie API.
  describe "video sections" do
    let(:client) { instance_double(ZenDownloader::Client) }
    let(:result) { ZenDownloader::ChapterDownloadResult.new(chapter_id: "ch", chapter_title: "Ch") }

    def chapter_with(*sections)
      ZenDownloader::Chapter.new({ "chapter" => { "id" => "ch", "title" => "Ch", "sections" => sections } }, "c", "Course", number: 1)
    end

    def lesson(hls_url:, broadcast_status: "archive", length: 5400)
      instance_double(ZenDownloader::Lesson, hls_url: hls_url, broadcast_status: broadcast_status, length: length,
                                             start_offset: 600)
    end

    def movie(hls_url:, length: 60)
      instance_double(ZenDownloader::MovieInfo, hls_url: hls_url, length: length)
    end

    def queued_tasks(chapter, dir, **options)
      tasks = nil
      allow(cli).to receive(:download_parallel) { |t, _| tasks = t; [] }
      cli.send(:download_videos, client, chapter, dir, 1, result, **options)
      tasks
    end

    describe "lesson trimming" do
      let(:chapter) do
        chapter_with(
          { "id" => "m1", "title" => "Movie", "resource_type" => "movie" },
          { "id" => "l1", "title" => "Lesson", "resource_type" => "lesson", "broadcast_status" => "archive" }
        )
      end

      before do
        allow(client).to receive(:fetch_movie_info).and_return(movie(hls_url: "https://x/m.m3u8"))
        allow(client).to receive(:fetch_lesson).and_return(lesson(hls_url: "https://x/l.m3u8"))
      end

      it "trims the lesson from its start offset and its quiet stretches, and leaves the movie alone" do
        tasks = nil
        Dir.mktmpdir { |dir| expect { tasks = queued_tasks(chapter, dir) }.to output.to_stdout }
        expect(tasks.map { |t| t[:trim] }).to eq([
          nil,
          ZenDownloader::HlsDownloader::Trim.new(head_seconds: 600, quiet_stretches: true)
        ])
      end

      it "trims nothing with --no-trim-lessons" do
        tasks = nil
        Dir.mktmpdir { |dir| expect { tasks = queued_tasks(chapter, dir, trim_lessons: false) }.to output.to_stdout }
        expect(tasks.map { |t| t[:trim] }).to eq([nil, nil])
      end
    end

    it "downloads an archived lesson from the lesson API, numbered among the chapter's videos" do
      chapter = chapter_with(
        { "id" => "m1", "title" => "Intro movie", "resource_type" => "movie" },
        { "id" => "l1", "title" => "Live lesson", "resource_type" => "lesson", "broadcast_status" => "archive" },
        { "id" => "r1", "title" => "Report", "resource_type" => "report" }
      )
      allow(client).to receive(:fetch_movie_info).with("c", "ch", "m1").and_return(movie(hls_url: "https://x/m.m3u8"))
      allow(client).to receive(:fetch_lesson).with("c", "ch", "l1").and_return(lesson(hls_url: "https://x/l.m3u8"))

      tasks = nil
      Dir.mktmpdir do |dir|
        expect { tasks = queued_tasks(chapter, dir) }.to output(/Downloading 2 videos/).to_stdout
        expect(tasks.map { |t| [t[:filename], t[:hls_url], t[:duration], t[:index], t[:total]] }).to eq([
          ["01_Intro_movie.mp4", "https://x/m.m3u8", 60, 1, 2],
          ["02_Live_lesson.mp4", "https://x/l.m3u8", 5400, 2, 2]
        ])
        expect(tasks.last[:output_path]).to eq(File.join(dir, "02_Live_lesson.mp4"))
      end
      expect(client).not_to have_received(:fetch_movie_info).with("c", "ch", "l1")
      expect(result).to be_complete
    end

    it "numbers a movie-only chapter exactly as before" do
      chapter = chapter_with(
        { "id" => "m1", "title" => "First", "resource_type" => "movie" },
        { "id" => "e1", "title" => "Quiz", "resource_type" => "exercise" },
        { "id" => "m2", "title" => "Second", "resource_type" => "movie" }
      )
      allow(client).to receive(:fetch_movie_info).and_return(movie(hls_url: "https://x/m.m3u8"))

      tasks = nil
      Dir.mktmpdir do |dir|
        expect { tasks = queued_tasks(chapter, dir) }.to output.to_stdout
      end
      expect(tasks.map { |t| [t[:filename], t[:index], t[:total]] })
        .to eq([["01_First.mp4", 1, 2], ["02_Second.mp4", 2, 2]])
    end

    it "skips a lesson without an archive yet and records it so a later run retries" do
      chapter = chapter_with(
        { "id" => "l1", "title" => "Upcoming", "resource_type" => "lesson", "broadcast_status" => "before_open" }
      )
      allow(client).to receive(:fetch_lesson).and_return(lesson(hls_url: nil, broadcast_status: "before_open"))

      tasks = :not_called
      Dir.mktmpdir do |dir|
        expect { tasks = queued_tasks(chapter, dir) }
          .to output(%r{\[1/1\] Upcoming - Archive video not available yet \(broadcast_status: before_open\).*later run}).to_stdout
        expect(Dir.children(dir)).to be_empty
      end
      expect(tasks).to be_nil
      expect(result.issues.map(&:to_h))
        .to eq([{ kind: :no_archive, section_title: "Upcoming", detail: "broadcast_status: before_open" }])
    end

    it "skips a locked lesson like a locked movie" do
      chapter = chapter_with({ "id" => "l1", "title" => "Gated", "resource_type" => "lesson" })
      allow(client).to receive(:fetch_lesson).and_raise(ZenDownloader::SectionLockedError, "locked")

      Dir.mktmpdir do |dir|
        expect { cli.send(:download_videos, client, chapter, dir, 1, result) }
          .to output(/Gated - Not unlocked yet, skipping/).to_stdout
      end
      expect(result.issues.map { |i| [i.kind, i.section_title] }).to eq([[:locked, "Gated"]])
    end
  end

  # The sync command needs to know a chapter is not fully downloaded, so every
  # skip or failure that a later run could fix is recorded, not only printed.
  describe "issues recorded while downloading a chapter" do
    let(:client) { instance_double(ZenDownloader::Client) }
    let(:result) { ZenDownloader::ChapterDownloadResult.new(chapter_id: "ch", chapter_title: "Ch") }

    def chapter_with(*sections)
      ZenDownloader::Chapter.new({ "chapter" => { "id" => "ch", "title" => "Ch", "sections" => sections } }, "c", "Course", number: 1)
    end

    it "records a failed video download" do
      chapter = chapter_with({ "id" => "m1", "title" => "Movie", "resource_type" => "movie" })
      allow(client).to receive(:fetch_movie_info)
        .and_return(instance_double(ZenDownloader::MovieInfo, hls_url: "https://example.com/a.m3u8", length: 10))
      allow(cli).to receive(:download_with_progress).and_raise(ZenDownloader::Error, "ffmpeg failed (exit code: 1)")

      # The progress bar needs a real IO (it queries the terminal size).
      Dir.mktmpdir do |dir|
        expect { cli.send(:download_videos, client, chapter, dir, 1, result) }
          .to output(/01_Movie.mp4: ffmpeg failed/).to_stdout_from_any_process
      end
      expect(result.issues.map(&:to_h))
        .to eq([{ kind: :video_failed, section_title: "Movie", detail: "ffmpeg failed (exit code: 1)" }])
    end

    it "does not record a video that already exists" do
      chapter = chapter_with({ "id" => "m1", "title" => "Movie", "resource_type" => "movie" })
      allow(client).to receive(:fetch_movie_info)
        .and_return(instance_double(ZenDownloader::MovieInfo, hls_url: "https://example.com/a.m3u8", length: 10))

      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "01_Movie.mp4"), "")
        expect { cli.send(:download_videos, client, chapter, dir, 1, result) }
          .to output(/Already exists/).to_stdout
      end
      expect(result).to be_complete
    end

    it "records a failed reference download" do
      chapter = chapter_with({ "id" => "m1", "title" => "Movie", "resource_type" => "movie" })
      reference = ZenDownloader::Reference.new(title: "Movie", url: "https://example.com/ref")
      allow(client).to receive(:fetch_section_references).and_return([reference])
      allow(client).to receive(:render_reference_to_pdf).and_raise(ZenDownloader::Error, "boom")

      Dir.mktmpdir do |dir|
        expect { cli.send(:download_references, client, "c", "ch", chapter, dir, result) }
          .to output(/Movie - failed: boom/).to_stdout
      end
      expect(result.issues.map(&:to_h)).to eq([{ kind: :reference_failed, section_title: "Movie", detail: "boom" }])
    end

    it "records a failed exercise download" do
      chapter = chapter_with({ "id" => "e1", "title" => "Quiz", "resource_type" => "exercise" })
      allow(client).to receive(:fetch_exercise).and_raise(ZenDownloader::Error, "boom")

      Dir.mktmpdir do |dir|
        expect { cli.send(:download_exercises, client, chapter, dir, result) }
          .to output(/Quiz - failed: boom/).to_stdout
      end
      expect(result.issues.map(&:to_h)).to eq([{ kind: :exercise_failed, section_title: "Quiz", detail: "boom" }])
    end

    it "returns the chapter result from download_chapter" do
      cli = described_class.new([], { references: false, references_only: false, exercises: false })
      chapter = chapter_with({ "id" => "m1", "title" => "Locked", "resource_type" => "movie" })
      allow(client).to receive(:fetch_chapter).with("c", "ch").and_return(chapter)
      allow(client).to receive(:fetch_movie_info).and_raise(ZenDownloader::SectionLockedError, "locked")

      returned = nil
      Dir.mktmpdir do |dir|
        expect { returned = cli.send(:download_chapter, client, "c", "ch", dir, 1) }.to output.to_stdout
      end
      expect(returned).to be_a(ZenDownloader::ChapterDownloadResult)
      expect(returned.chapter_id).to eq("ch")
      expect(returned.issues.map(&:kind)).to eq([:locked])
    end
  end
end

RSpec.describe ZenDownloader::CLI, "#sync" do
  let(:config) { instance_double(ZenDownloader::Config, download_dir: "/videos") }
  let(:client) { instance_double(ZenDownloader::Client, quit: nil) }
  let(:sync) { instance_double(ZenDownloader::Sync) }
  let(:report) { instance_double(ZenDownloader::Sync::Report, success?: true) }

  def cli(options = {})
    described_class.new([], { parallel: 6, dry_run: false }.merge(options))
  end

  before do
    allow(ZenDownloader::Config).to receive(:new).and_return(config)
    allow(ZenDownloader::Client).to receive(:new).with(config).and_return(client)
    allow(ZenDownloader::Sync).to receive(:new).and_return(sync)
    allow(sync).to receive(:run).and_return(report)
  end

  def exit_status
    yield
    0
  rescue SystemExit => e
    e.status
  end

  it "exits 0 when every target was completed" do
    expect(exit_status { cli.sync }).to eq(0)
    expect(sync).to have_received(:run).with(dry_run: false)
    expect(client).to have_received(:quit)
  end

  it "exits 1 when a target failed" do
    allow(report).to receive(:success?).and_return(false)
    expect(exit_status { cli.sync }).to eq(1)
  end

  it "passes --dry-run and the output directory through" do
    expect(exit_status { cli(dry_run: true, output: "/tmp/zen").sync }).to eq(0)
    expect(sync).to have_received(:run).with(dry_run: true)
    expect(ZenDownloader::Sync).to have_received(:new).with(hash_including(client: client, output_dir: "/tmp/zen"))
  end

  it "downloads every part of a chapter regardless of the download flags" do
    download = nil
    allow(ZenDownloader::Sync).to receive(:new) { |**kwargs| download = kwargs[:download]; sync }
    command = cli
    exit_status { command.sync }

    chapter = instance_double(ZenDownloader::Chapter)
    allow(command).to receive(:download_fetched_chapter).and_return(:result)
    expect(download.call(chapter)).to eq(:result)
    expect(command).to have_received(:download_fetched_chapter)
      .with(client, chapter, "/videos", 6, references: true, references_only: false, exercises: true,
                                           trim_lessons: true)
  end

  it "passes --no-trim-lessons through" do
    download = nil
    allow(ZenDownloader::Sync).to receive(:new) { |**kwargs| download = kwargs[:download]; sync }
    command = cli(trim_lessons: false)
    exit_status { command.sync }

    allow(command).to receive(:download_fetched_chapter).and_return(:result)
    download.call(:chapter)
    expect(command).to have_received(:download_fetched_chapter)
      .with(client, :chapter, "/videos", 6, hash_including(trim_lessons: false))
  end

  it "aborts with the cause and a hint when the courses cannot be listed" do
    allow(sync).to receive(:run).and_raise(Ferrum::TimeoutError)

    status = nil
    expect { status = exit_status { cli.sync } }
      .to output(/Error: sync aborted.*Ferrum::TimeoutError.*\n.*zen-downloader login/).to_stdout
    expect(status).to eq(1)
    expect(client).to have_received(:quit)
  end

  it "aborts when the config is invalid" do
    allow(ZenDownloader::Config).to receive(:new).and_raise(ZenDownloader::Error, "username is required in config")

    status = nil
    expect { status = exit_status { cli.sync } }.to output(/username is required in config/).to_stdout
    expect(status).to eq(1)
  end
end

# Identical materials are saved once per chapter. A re-run must keep it that
# way even though the PDF that was kept is skipped as "already exists".
RSpec.describe ZenDownloader::CLI, "reference deduplication across runs" do
  let(:cli) { described_class.new }
  let(:client) { instance_double(ZenDownloader::Client) }
  let(:result) { ZenDownloader::ChapterDownloadResult.new(chapter_id: "ch", chapter_title: "Ch") }
  let(:rendered) { [] }
  let(:signature_checks) { [] }
  # URL => content; equal content means the same document.
  let(:contents) { { "u1" => "doc", "u2" => "doc", "u3" => "doc" } }

  let(:chapter) do
    ZenDownloader::Chapter.new(
      { "chapter" => { "id" => "ch", "title" => "Ch", "sections" => contents.keys.each_with_index.map do |_url, i|
        { "id" => "m#{i + 1}", "title" => "Movie #{i + 1}", "resource_type" => "movie" }
      end } },
      "c", "Course"
    )
  end

  before do
    chapter.sections.zip(contents.keys).each do |section, url|
      allow(client).to receive(:fetch_section_references).with("c", "ch", section)
        .and_return([ZenDownloader::Reference.new(title: section.title, url: url)])
    end
    allow(client).to receive(:render_reference_to_pdf) do |reference, path, skip_signatures:|
      signature = contents.fetch(reference.url)
      next [:duplicate, signature] if skip_signatures.include?(signature)

      rendered << File.basename(path)
      File.write(path, "pdf")
      [:html, signature]
    end
    allow(client).to receive(:reference_signature) do |reference|
      signature_checks << reference.url
      contents.fetch(reference.url)
    end
  end

  def run_in(dir)
    cli.send(:download_references, client, "c", "ch", chapter, dir, result)
  end

  it "saves a document shared by several sections once on the first run" do
    Dir.mktmpdir do |dir|
      expect { run_in(dir) }.to output(/Movie 2 - same material as an earlier section, skipping/).to_stdout
      expect(Dir.children(dir)).to eq(["01_Movie_1.pdf"])
    end
    expect(signature_checks).to be_empty
    expect(result).to be_complete
  end

  it "does not save the shared document again on a re-run" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "01_Movie_1.pdf"), "pdf")

      expect { run_in(dir) }
        .to output(/Checking 1 existing reference PDF.*Movie 2 - same material as an earlier section/m).to_stdout
      expect(Dir.children(dir)).to eq(["01_Movie_1.pdf"])
    end
    expect(rendered).to be_empty
    expect(signature_checks).to eq(["u1"])
    expect(result).to be_complete
  end

  context "when every reference already has its own file" do
    let(:contents) { { "u1" => "a", "u2" => "b" } }

    it "opens no reference page" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "01_Movie_1.pdf"), "pdf")
        File.write(File.join(dir, "02_Movie_2.pdf"), "pdf")

        expect { run_in(dir) }.to output(/02_Movie_2.pdf already exists, skipping/).to_stdout
      end
      expect(signature_checks).to be_empty
      expect(rendered).to be_empty
      expect(result).to be_complete
    end
  end

  context "when a later reference is a new document" do
    let(:contents) { { "u1" => "doc", "u2" => "doc", "u3" => "other" } }

    it "renders and saves only the new one" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "01_Movie_1.pdf"), "pdf")

        expect { run_in(dir) }.to output(/Movie 3 - saved 03_Movie_3.pdf/).to_stdout
        expect(Dir.children(dir).sort).to eq(["01_Movie_1.pdf", "03_Movie_3.pdf"])
      end
      expect(signature_checks).to eq(["u1"])
      expect(result).to be_complete
    end
  end

  # Without the kept PDF's signature a missing reference may be a duplicate
  # or new; saving it could litter the folder, so nothing is rendered and the
  # issues keep sync from marking the chapter until a later run succeeds.
  context "when checking an existing PDF fails" do
    before do
      allow(client).to receive(:reference_signature).and_raise(Ferrum::TimeoutError)
    end

    it "records issues and renders nothing" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "01_Movie_1.pdf"), "pdf")

        expect { run_in(dir) }.to output(/Movie 1 - could not check 01_Movie_1.pdf.*Movie 2 - not saved/m).to_stdout
        expect(Dir.children(dir)).to eq(["01_Movie_1.pdf"])
      end
      expect(rendered).to be_empty
      expect(result.issues.map { |i| [i.kind, i.section_title] }).to eq([
        [:reference_failed, "Movie 1"], [:reference_failed, "Movie 2"], [:reference_failed, "Movie 3"]
      ])
    end
  end
end

RSpec.describe ZenDownloader::CLI, "video download" do
  let(:cli) { described_class.new }
  let(:pool) { instance_double(ZenDownloader::SegmentPool, shutdown: nil) }
  let(:hls) { instance_double(ZenDownloader::HlsDownloader) }
  let(:url) { "https://example.com/master.m3u8" }
  let(:trim) { ZenDownloader::HlsDownloader::Trim.new(head_seconds: 600, quiet_stretches: true) }

  describe "#download_with_progress (private)" do
    before do
      allow(ZenDownloader::HlsDownloader).to receive(:new).with(pool: pool).and_return(hls)
    end

    it "downloads the segments itself and passes its progress on" do
      allow(hls).to receive(:download).with(url, "/out/01.mp4", trim: nil).and_yield(0.5).and_yield(1.0)
      progress = []
      cli.send(:download_with_progress, url, "/out/01.mp4", 60, segment_pool: pool) { |f| progress << f }
      expect(progress).to eq([0.5, 1.0])
    end

    it "passes the trim on and returns what was trimmed" do
      trimmed = ZenDownloader::HlsDownloader::TrimResult.new(head_seconds: 600, break_seconds: 300, break_count: 1,
                                                             tail_seconds: 150, warning: nil)
      allow(hls).to receive(:download).with(url, "/out/01.mp4", trim: trim).and_return(trimmed)
      expect(cli.send(:download_with_progress, url, "/out/01.mp4", 60, segment_pool: pool, trim: trim)).to eq(trimmed)
    end

    it "falls back to the direct ffmpeg download with one line saying why" do
      allow(hls).to receive(:download)
        .and_raise(ZenDownloader::HlsDownloader::UnsupportedPlaylist, "segments are encrypted (#EXT-X-KEY METHOD=AES-128)")
      allow(cli).to receive(:download_with_ffmpeg).and_yield(0.25)
      progress = []

      expect { cli.send(:download_with_progress, url, "/out/01.mp4", 60, segment_pool: pool) { |f| progress << f } }
        .to output("01.mp4: segments are encrypted (#EXT-X-KEY METHOD=AES-128); " \
                   "falling back to a direct ffmpeg download (slower)\n").to_stdout
      expect(cli).to have_received(:download_with_ffmpeg).with(url, "/out/01.mp4", 60)
      expect(progress).to eq([0.25])
    end

    it "says the silence is not trimmed when it falls back for a lesson" do
      allow(hls).to receive(:download).and_raise(ZenDownloader::HlsDownloader::UnsupportedPlaylist, "encrypted")
      allow(cli).to receive(:download_with_ffmpeg)

      result = :unset
      expect { result = cli.send(:download_with_progress, url, "/out/01.mp4", 60, segment_pool: pool, trim: trim) }
        .to output("01.mp4: encrypted; falling back to a direct ffmpeg download (slower, silence not trimmed)\n")
        .to_stdout
      expect(result).to be_nil
    end

    it "does not fall back on a network failure" do
      allow(hls).to receive(:download).and_raise(ZenDownloader::Error, "Could not download segment")
      allow(cli).to receive(:download_with_ffmpeg)

      expect { cli.send(:download_with_progress, url, "/out/01.mp4", 60, segment_pool: pool) }
        .to raise_error(ZenDownloader::Error, /Could not download segment/)
      expect(cli).not_to have_received(:download_with_ffmpeg)
    end
  end

  describe "#download_parallel (private)" do
    def task(index, trim: nil)
      { index: index, total: 2, title: "Movie #{index}", hls_url: url, output_path: "/out/#{index}.mp4",
        filename: "#{index}.mp4", duration: 60, trim: trim }
    end

    it "shares one segment pool between all videos and shuts it down afterwards" do
      allow(ZenDownloader::SegmentPool).to receive(:new).and_return(pool)
      pools = Queue.new
      allow(cli).to receive(:download_with_progress) do |*_, segment_pool:, **, &block|
        pools << segment_pool
        block.call(0.5)
        nil
      end

      errors = nil
      expect { errors = cli.send(:download_parallel, [task(1), task(2)], 2) }.to output.to_stdout_from_any_process
      expect(errors).to be_empty
      expect(ZenDownloader::SegmentPool).to have_received(:new).once
      expect(Array.new(pools.size) { pools.pop }).to eq([pool, pool])
      expect(pool).to have_received(:shutdown)
    end

    it "prints what was trimmed from each lesson once the progress bars are done" do
      allow(ZenDownloader::SegmentPool).to receive(:new).and_return(pool)
      trimmed = ZenDownloader::HlsDownloader::TrimResult.new(head_seconds: 600, break_seconds: 300, break_count: 1,
                                                             tail_seconds: 153, warning: nil)
      allow(cli).to receive(:download_with_progress) { |*_, trim:, **| trim && trimmed }

      line = "  - 2.mp4: trimmed 600 s of lead-in, 300 s of breaks (1) and 153 s of trailing silence"
      expect { cli.send(:download_parallel, [task(1), task(2, trim: trim)], 2) }
        .to output(/\nTrimmed lesson silence:\n#{Regexp.escape(line)}\n\z/)
        .to_stdout_from_any_process
      expect(cli).to have_received(:download_with_progress).with(url, "/out/2.mp4", 60, segment_pool: pool, trim: trim)
      expect(cli).to have_received(:download_with_progress).with(url, "/out/1.mp4", 60, segment_pool: pool, trim: nil)
    end
  end
end
