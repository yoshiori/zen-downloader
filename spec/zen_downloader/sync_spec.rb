# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe ZenDownloader::Sync do
  let(:client) { instance_double(ZenDownloader::Client) }
  let(:out) { StringIO.new }
  let(:now) { Time.new(2026, 12, 7, 6, 30, 0, "+09:00") }
  let(:downloads) { [] }
  let(:output_dir) { @output_dir }

  around do |example|
    Dir.mktmpdir do |dir|
      @output_dir = dir
      example.run
    end
  end

  # Writes every expected file, as a successful download would, unless the
  # test overrides what happens via download_behaviour.
  let(:download_behaviour) { ->(chapter, dir) { write_expected_files(chapter, dir) } }
  let(:download) do
    lambda do |chapter|
      downloads << chapter.id
      dir = ZenDownloader::OutputLayout.chapter_dir(output_dir, chapter.course_title, chapter.number, chapter.title)
      FileUtils.mkdir_p(dir)
      download_behaviour.call(chapter, dir) || ZenDownloader::ChapterDownloadResult.new(chapter_id: chapter.id, chapter_title: chapter.title)
    end
  end
  let(:sync) { described_class.new(client: client, output_dir: output_dir, download: download, out: out, clock: -> { now }) }

  def chapter_entry(id, title, status)
    { "id" => id, "title" => title, "resource_type" => "chapter",
      "progress" => { "total_count" => 2, "passed_count" => status == "passed" ? 2 : 1, "status" => status } }
  end

  def course(id, title, chapters)
    ZenDownloader::Course.new({ "course" => { "id" => id, "title" => "#{title} (course)",
                                              "subject_category" => { "title" => title }, "chapters" => chapters } })
  end

  def chapter(course_id, course_title, id, number, title, unavailable: [])
    ZenDownloader::Chapter.new(
      { "chapter" => { "id" => id, "title" => title, "sections" => [
        { "id" => "#{id}m1", "title" => "Intro movie", "resource_type" => "movie" },
        { "id" => "#{id}e1", "title" => "Quiz", "resource_type" => "exercise" },
        { "id" => "#{id}l1", "title" => "Live lesson", "resource_type" => "lesson" },
        { "id" => "#{id}r1", "title" => "Report", "resource_type" => "report" }
      ].map { |s| unavailable.include?(s["title"]) ? s.merge("content_available" => false) : s } } },
      course_id, course_title, number: number
    )
  end

  def write_expected_files(_chapter, dir)
    %w[01_Intro_movie.mp4 02_Live_lesson.mp4 01_Quiz_確認テスト.json 02_Report_確認レポート.json].each do |name|
      File.write(File.join(dir, name), "data")
    end
    nil
  end

  def chapter_dir(course_title, number, chapter_title)
    ZenDownloader::OutputLayout.chapter_dir(output_dir, course_title, number, chapter_title)
  end

  def marker_path(course_title, number, chapter_title)
    File.join(chapter_dir(course_title, number, chapter_title), described_class::MARKER_FILENAME)
  end

  def write_marker(course_title, number, chapter_title)
    FileUtils.mkdir_p(chapter_dir(course_title, number, chapter_title))
    File.write(marker_path(course_title, number, chapter_title), "{}")
  end

  def enroll(*courses)
    allow(client).to receive(:fetch_my_courses).and_return(
      courses.map { |c| ZenDownloader::EnrolledCourse.new({ "id" => c.id, "title" => c.title }) }
    )
    courses.each { |c| allow(client).to receive(:fetch_course).with(c.id).and_return(c) }
  end

  def allow_chapter(course_id, course_title, id, number, title, unavailable: [])
    allow(client).to receive(:fetch_chapter).with(course_id, id)
                                            .and_return(chapter(course_id, course_title, id, number, title,
                                                                unavailable: unavailable))
  end

  def summary
    out.string[/^Sync summary\n.*\z/m]
  end

  describe "target selection" do
    before do
      enroll(course(1, "CS 概論", [
        chapter_entry(11, "第1回 Passed", "passed"),
        chapter_entry(12, "第2回 Ready", "ready"),
        chapter_entry(13, "第3回 Marked", "passed")
      ]))
      allow_chapter(1, "CS 概論", 11, 1, "第1回 Passed")
      write_marker("CS 概論", 3, "第3回 Marked")
    end

    it "downloads only passed chapters without a marker" do
      sync.run
      expect(downloads).to eq([11])
      expect(client).not_to have_received(:fetch_chapter).with(1, 12)
      expect(client).not_to have_received(:fetch_chapter).with(1, 13)
    end

    it "never marks a chapter that is not passed" do
      sync.run
      expect(File).not_to exist(marker_path("CS 概論", 2, "第2回 Ready"))
    end

    it "counts each outcome in the totals" do
      sync.run
      expect(summary).to eq(<<~TEXT)
        Sync summary
          completed: CS_概論/01._Passed
          totals: completed=1 failed=0 already_complete=1 not_passed=1 unavailable=0
      TEXT
    end
  end

  # The pipeline numbers lectures by the directory name, so it must follow the
  # course order even when the title has no number in the "NN." form.
  describe "directory naming" do
    before do
      enroll(course(1, "情報処理概論", [
        chapter_entry(11, "第1回 導入、2進法", "ready"),
        chapter_entry(12, "第2回 基礎理論", "passed")
      ]))
      allow_chapter(1, "情報処理概論", 12, 2, "第2回 基礎理論")
    end

    it "numbers the chapter directory by its position in the course" do
      expect(sync.run).to be_success
      expect(File).to exist(File.join(output_dir, "情報処理概論", "02._基礎理論", described_class::MARKER_FILENAME))
    end
  end

  describe "a verified chapter" do
    before do
      enroll(course(1, "CS 概論", [chapter_entry(11, "第1回 Passed", "passed")]))
      allow_chapter(1, "CS 概論", 11, 1, "第1回 Passed")
    end

    it "gets a marker describing what was verified" do
      report = sync.run

      expect(report).to be_success
      expect(JSON.parse(File.read(marker_path("CS 概論", 1, "第1回 Passed"), encoding: "UTF-8"))).to eq(
        "schema_version" => 2,
        "course_id" => 1,
        "chapter_id" => 11,
        "course_title" => "CS 概論",
        "chapter_title" => "第1回 Passed",
        "chapter_number" => 1,
        "chapter_display_title" => "Passed",
        "completed_at" => "2026-12-07T06:30:00+09:00",
        "video_count" => 2,
        "exercise_count" => 2,
        "unavailable_sections" => []
      )
    end

    it "writes the marker through a temporary file renamed into place" do
      allow(File).to receive(:rename).and_call_original

      sync.run

      expect(File).to have_received(:rename)
        .with(a_string_starting_with(chapter_dir("CS 概論", 1, "第1回 Passed")), marker_path("CS 概論", 1, "第1回 Passed"))
      expect(Dir.children(chapter_dir("CS 概論", 1, "第1回 Passed"))).not_to include(a_string_matching(/tmp/))
    end

    # A chapter downloaded before sync existed only needs verifying.
    it "marks an already downloaded chapter without the marker" do
      write_expected_files(nil, FileUtils.mkdir_p(chapter_dir("CS 概論", 1, "第1回 Passed")).first)

      expect(sync.run).to be_success
      expect(File).to exist(marker_path("CS 概論", 1, "第1回 Passed"))
    end
  end

  # Observed: a passed chapter's exercise with content_available: false only
  # shows a permission message, so it can never be downloaded again.
  describe "a section the service no longer serves" do
    let(:download_behaviour) do
      lambda do |_chapter, dir|
        %w[01_Intro_movie.mp4 02_Live_lesson.mp4 02_Report_確認レポート.json].each { |n| File.write(File.join(dir, n), "data") }
        nil
      end
    end

    before do
      enroll(course(1, "CS 概論", [chapter_entry(11, "第1回 Passed", "passed")]))
      allow_chapter(1, "CS 概論", 11, 1, "第1回 Passed", unavailable: ["Quiz"])
    end

    def marker
      JSON.parse(File.read(marker_path("CS 概論", 1, "第1回 Passed"), encoding: "UTF-8"))
    end

    it "completes the chapter and records the section in the marker" do
      expect(sync.run).to be_success
      expect(marker).to include("exercise_count" => 1, "unavailable_sections" => ["Quiz"])
    end

    it "counts it at the end of the totals line" do
      sync.run
      expect(summary).to eq(<<~TEXT)
        Sync summary
          completed: CS_概論/01._Passed
          totals: completed=1 failed=0 already_complete=0 not_passed=0 unavailable=1
      TEXT
    end

    context "when its file was saved by an earlier download" do
      let(:download_behaviour) { ->(chapter, dir) { write_expected_files(chapter, dir) } }

      it "verifies and counts the file as usual" do
        expect(sync.run).to be_success
        expect(marker).to include("exercise_count" => 2, "unavailable_sections" => [])
        expect(summary).to include("unavailable=0")
      end
    end
  end

  describe "a video the service no longer serves" do
    let(:download_behaviour) do
      lambda do |_chapter, dir|
        %w[02_Live_lesson.mp4 01_Quiz_確認テスト.json 02_Report_確認レポート.json].each { |n| File.write(File.join(dir, n), "data") }
        nil
      end
    end

    before do
      enroll(course(1, "CS 概論", [chapter_entry(11, "第1回 Passed", "passed")]))
      allow_chapter(1, "CS 概論", 11, 1, "第1回 Passed", unavailable: ["Intro movie"])
    end

    it "still fails the chapter" do
      expect(sync.run).not_to be_success
      expect(summary).to include("failed: CS_概論/01._Passed (missing_file)")
    end
  end

  describe "verification failures" do
    before do
      enroll(course(1, "CS 概論", [chapter_entry(11, "第1回 Passed", "passed")]))
      allow_chapter(1, "CS 概論", 11, 1, "第1回 Passed")
    end

    def expect_failed_without_marker(reason)
      report = sync.run
      expect(report).not_to be_success
      expect(File).not_to exist(marker_path("CS 概論", 1, "第1回 Passed"))
      expect(summary).to eq(<<~TEXT)
        Sync summary
          failed: CS_概論/01._Passed (#{reason})
          totals: completed=0 failed=1 already_complete=0 not_passed=0 unavailable=0
      TEXT
    end

    context "when the download recorded issues" do
      let(:download_behaviour) do
        lambda do |chapter, dir|
          write_expected_files(chapter, dir)
          result = ZenDownloader::ChapterDownloadResult.new(chapter_id: chapter.id, chapter_title: chapter.title)
          result.add_issue(:no_archive, "Live lesson", "broadcast_status: before_open")
          result.add_issue(:reference_failed, "Intro movie", "boom")
          result.add_issue(:reference_failed, "Live lesson", "boom")
          result
        end
      end

      it "fails with the issue kinds" do
        expect_failed_without_marker("no_archive, reference_failed")
      end
    end

    context "when a video is missing despite a complete result" do
      let(:download_behaviour) do
        ->(chapter, dir) { write_expected_files(chapter, dir); File.delete(File.join(dir, "02_Live_lesson.mp4")); nil }
      end

      it "fails" do
        expect_failed_without_marker("missing_file")
        expect(out.string).to include("02_Live_lesson.mp4")
      end
    end

    context "when an exercise JSON is empty despite a complete result" do
      let(:download_behaviour) do
        ->(chapter, dir) { write_expected_files(chapter, dir); File.write(File.join(dir, "02_Report_確認レポート.json"), ""); nil }
      end

      it "fails" do
        expect_failed_without_marker("empty_file")
        expect(out.string).to include("02_Report_確認レポート.json")
      end
    end

    context "when the download raises" do
      let(:download_behaviour) { ->(_chapter, _dir) { raise Ferrum::TimeoutError } }

      it "fails with the error class and message" do
        expect_failed_without_marker("Ferrum::TimeoutError: #{Ferrum::TimeoutError.new.message}")
      end
    end

    # The marker check uses the titles from the course listing; if the chapter
    # API disagreed, the marker would land where the next run never looks.
    context "when the chapter API names the chapter differently from the course listing" do
      before { allow_chapter(1, "CS 概論", 11, 1, "第1回 Renamed") }

      it "fails without downloading" do
        sync.run
        expect(downloads).to be_empty
        expect(summary).to include("failed: CS_概論/01._Passed (ZenDownloader::Error: ")
      end
    end
  end

  describe "error isolation" do
    before do
      enroll(
        course(1, "Broken", []),
        course(2, "CS 概論", [chapter_entry(21, "第1回 Fails", "passed"), chapter_entry(22, "第2回 Works", "passed")])
      )
      allow(client).to receive(:fetch_course).with(1).and_raise(ZenDownloader::Error, "API error: 500")
      allow(client).to receive(:fetch_chapter).with(2, 21).and_raise(Ferrum::DeadBrowserError, "Browser is dead")
      allow_chapter(2, "CS 概論", 22, 2, "第2回 Works")
    end

    it "keeps going after a course or chapter fails and reports every failure" do
      report = sync.run

      expect(report).not_to be_success
      expect(downloads).to eq([22])
      expect(summary).to eq(<<~TEXT)
        Sync summary
          completed: CS_概論/02._Works
          failed: Broken (ZenDownloader::Error: API error: 500)
          failed: CS_概論/01._Fails (Ferrum::DeadBrowserError: Browser is dead)
          totals: completed=1 failed=2 already_complete=0 not_passed=0 unavailable=0
      TEXT
    end
  end

  it "propagates a failure to list the enrolled courses" do
    allow(client).to receive(:fetch_my_courses).and_raise(ZenDownloader::AuthenticationError, "Login failed")
    expect { sync.run }.to raise_error(ZenDownloader::AuthenticationError)
  end

  it "succeeds with nothing to do" do
    enroll(course(1, "CS 概論", [chapter_entry(11, "第1回 Ready", "ready")]))

    expect(sync.run).to be_success
    expect(summary).to eq(<<~TEXT)
      Sync summary
        totals: completed=0 failed=0 already_complete=0 not_passed=1 unavailable=0
    TEXT
  end

  describe "dry run" do
    before do
      enroll(
        course(1, "CS 概論", [chapter_entry(11, "第1回 Passed", "passed"), chapter_entry(12, "第2回 Ready", "ready"),
                              chapter_entry(13, "第3回 Marked", "passed")]),
        course(2, "法学", [chapter_entry(21, "第1回 Passed", "passed")])
      )
      write_marker("CS 概論", 3, "第3回 Marked")
      allow(client).to receive(:fetch_chapter)
    end

    it "downloads and marks nothing" do
      expect(sync.run(dry_run: true)).to be_success
      expect(downloads).to be_empty
      expect(client).not_to have_received(:fetch_chapter)
      expect(File).not_to exist(marker_path("CS 概論", 1, "第1回 Passed"))
    end

    it "prints the chapters that would be downloaded per course and the totals" do
      sync.run(dry_run: true)
      expect(out.string).to eq(<<~TEXT)
        Course: CS_概論
          would download: 01._Passed
        Course: 法学
          would download: 01._Passed

        Sync summary
          totals: completed=0 failed=0 already_complete=1 not_passed=1 would_download=2 unavailable=0
      TEXT
    end
  end
end
