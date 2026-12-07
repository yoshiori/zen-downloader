# frozen_string_literal: true

require "spec_helper"

RSpec.describe ZenDownloader::Reference do
  it "exposes a title and url" do
    ref = described_class.new(title: "教材A", url: "https://example.com/a")
    expect(ref.title).to eq("教材A")
    expect(ref.url).to eq("https://example.com/a")
  end
end

RSpec.describe ZenDownloader::MovieInfo do
  describe "#references" do
    it "extracts references from the movie reference schema (content_urls array)" do
      data = {
        "id" => 31_478_168_554,
        "title" => "講師紹介/コースの概要",
        "references" => [
          {
            "reference_type" => "html",
            "content_urls" => ["https://www.nnn.ed.nico/contents/courses/1/chapters/2/movies/3/references"]
          }
        ]
      }
      movie = described_class.new(data)
      expect(movie.references.length).to eq(1)
      expect(movie.references.first.url)
        .to eq("https://www.nnn.ed.nico/contents/courses/1/chapters/2/movies/3/references")
      expect(movie.references.first.title).to eq("講師紹介/コースの概要")
    end

    it "returns an empty array when there are no references" do
      movie = described_class.new("id" => 1, "title" => "t")
      expect(movie.references).to eq([])
    end

    it "flattens multiple content_urls into separate references" do
      data = {
        "title" => "t",
        "references" => [{ "reference_type" => "html", "content_urls" => %w[https://a https://b] }]
      }
      movie = described_class.new(data)
      expect(movie.references.map(&:url)).to eq(%w[https://a https://b])
    end
  end
end

RSpec.describe ZenDownloader::Lesson do
  let(:data) do
    {
      "lesson" => {
        "id" => 55_410_154_544,
        "title" => "数字で見るIT革命（後半）",
        "references" => [
          {
            "id" => nil,
            "title" => "ネットワーク産業論_04",
            "content_url" => "https://www.nnn.ed.nico/contents/courses/1/chapters/2/lessons/3/references?content_type=zen_univ"
          }
        ]
      }
    }
  end

  describe "#initialize" do
    it "extracts id and title" do
      lesson = described_class.new(data)
      expect(lesson.id).to eq(55_410_154_544)
      expect(lesson.title).to eq("数字で見るIT革命（後半）")
    end
  end

  describe "#references" do
    it "extracts references from the lesson reference schema (content_url)" do
      lesson = described_class.new(data)
      expect(lesson.references.length).to eq(1)
      expect(lesson.references.first.title).to eq("ネットワーク産業論_04")
      expect(lesson.references.first.url).to include("/lessons/3/references")
    end

    it "returns an empty array when references key is missing" do
      lesson = described_class.new("lesson" => { "id" => 1, "title" => "t" })
      expect(lesson.references).to eq([])
    end
  end

  describe "archive video" do
    def lesson_with(attrs)
      described_class.new("lesson" => { "id" => 1, "title" => "t" }.merge(attrs))
    end

    let(:hls) { "https://cdn-private.nnn.ed.nico/archive/playlist.m3u8" }

    it "exposes the archive HLS URL and length of an archived lesson" do
      lesson = lesson_with("broadcast_status" => "archive", "length" => 5400,
                           "archive" => { "url" => { "hls" => hls }, "second" => 5400 })
      expect(lesson.broadcast_status).to eq("archive")
      expect(lesson.hls_url).to eq(hls)
      expect(lesson.length).to eq(5400)
    end

    it "uses the archive duration as length, since the recording runs longer than the lesson" do
      lesson = lesson_with("broadcast_status" => "archive", "length" => 5400,
                           "archive" => { "url" => { "hls" => hls }, "second" => 6240, "start_offset" => 600 })
      expect(lesson.length).to eq(6240)
    end

    it "falls back to the scheduled length when the archive has no duration" do
      lesson = lesson_with("broadcast_status" => "archive", "length" => 5400,
                           "archive" => { "url" => { "hls" => hls } })
      expect(lesson.length).to eq(5400)
    end

    it "has no HLS URL before the lesson is archived" do
      lesson = lesson_with("broadcast_status" => "before_broadcast", "length" => 5400,
                           "archive" => { "url" => { "hls" => hls } })
      expect(lesson.hls_url).to be_nil
    end

    it "has no HLS URL when the archive key is missing" do
      expect(lesson_with("broadcast_status" => "archive").hls_url).to be_nil
    end

    it "has no HLS URL when the archive URL is null or empty" do
      expect(lesson_with("broadcast_status" => "archive", "archive" => nil).hls_url).to be_nil
      expect(lesson_with("broadcast_status" => "archive", "archive" => { "url" => nil }).hls_url).to be_nil
      expect(lesson_with("broadcast_status" => "archive", "archive" => { "url" => { "hls" => "" } }).hls_url).to be_nil
    end

    it "exposes the archive start offset where the official player starts playback" do
      lesson = lesson_with("broadcast_status" => "archive",
                           "archive" => { "url" => { "hls" => hls }, "second" => 6240, "start_offset" => 600 })
      expect(lesson.start_offset).to eq(600)
    end

    it "truncates a fractional start offset to whole seconds" do
      expect(lesson_with("archive" => { "start_offset" => 600.7 }).start_offset).to eq(600)
      expect(lesson_with("archive" => { "start_offset" => "600" }).start_offset).to eq(600)
    end

    it "has a start offset of 0 when it is missing, negative or not a number" do
      expect(lesson_with({}).start_offset).to eq(0)
      expect(lesson_with("archive" => nil).start_offset).to eq(0)
      expect(lesson_with("archive" => { "start_offset" => nil }).start_offset).to eq(0)
      expect(lesson_with("archive" => { "start_offset" => -5 }).start_offset).to eq(0)
      expect(lesson_with("archive" => { "start_offset" => "soon" }).start_offset).to eq(0)
      expect(lesson_with("archive" => { "start_offset" => Float::INFINITY }).start_offset).to eq(0)
    end
  end
end

RSpec.describe ZenDownloader::Chapter do
  let(:data) do
    {
      "chapter" => {
        "id" => "ch1",
        "title" => "第1章",
        "sections" => [
          { "id" => 1, "resource_type" => "movie", "title" => "動画" },
          { "id" => 2, "resource_type" => "exercise", "title" => "確認テスト" },
          { "id" => 3, "resource_type" => "lesson", "title" => "授業" },
          { "id" => 4, "resource_type" => "report", "title" => "レポート" }
        ]
      }
    }
  end

  describe "#reference_sections" do
    it "returns only movie and lesson sections (which can carry references)" do
      chapter = described_class.new(data, "course1", "コース")
      types = chapter.reference_sections.map(&:resource_type)
      expect(types).to eq(%w[movie lesson])
    end
  end

  describe "#video_sections" do
    it "returns movie and lesson sections in chapter order" do
      chapter = described_class.new(data, "course1", "コース")
      expect(chapter.video_sections.map(&:id)).to eq([1, 3])
    end

    it "keeps #movies limited to movie sections" do
      chapter = described_class.new(data, "course1", "コース")
      expect(chapter.movies.map(&:id)).to eq([1])
    end
  end

  describe "#exercise_sections" do
    it "returns only exercise and report sections (which carry confirmation questions)" do
      chapter = described_class.new(data, "course1", "コース")
      types = chapter.exercise_sections.map(&:resource_type)
      expect(types).to eq(%w[exercise report])
    end
  end
end

RSpec.describe ZenDownloader::Section do
  describe "#content_unavailable?" do
    def section(extra)
      described_class.new({ "resource_type" => "exercise", "id" => 1, "title" => "Quiz" }.merge(extra))
    end

    it "is true only when the API says content_available is false" do
      expect(section("content_available" => false)).to be_content_unavailable
      expect(section("content_available" => true)).not_to be_content_unavailable
    end

    it "treats a missing content_available as available" do
      expect(section({})).not_to be_content_unavailable
    end
  end

  it "exposes the broadcast status of a live lesson section" do
    section = described_class.new(
      "resource_type" => "lesson", "id" => 34_184_219_320, "title" => "授業",
      "length" => 5640, "broadcast_status" => "archive"
    )
    expect(section.broadcast_status).to eq("archive")
    expect(section).to be_lesson
    expect(section).not_to be_movie
  end

  it "has no broadcast status for a movie section" do
    section = described_class.new("resource_type" => "movie", "id" => 1, "title" => "動画")
    expect(section.broadcast_status).to be_nil
    expect(section).not_to be_lesson
  end
end
