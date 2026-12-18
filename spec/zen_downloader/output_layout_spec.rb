# frozen_string_literal: true

require "spec_helper"

RSpec.describe ZenDownloader::OutputLayout do
  # The video pipeline relies on "NN._<title>" whatever ZEN calls the chapter;
  # the number is the chapter's position in the course, not read from the title.
  describe ".chapter_dir" do
    it "names the directory after the position and the title without its own number" do
      expect(described_class.chapter_dir("/out", "法学 Ⅰ", 1, "第1回 法/とは"))
        .to eq("/out/法学_Ⅰ/01._法_とは")
    end

    it "keeps the name of a chapter titled \"NN. title\" as before" do
      expect(described_class.chapter_dir("/out", "機械翻訳実践（自然科学）", 9, "09. 課題資料読解８"))
        .to eq("/out/機械翻訳実践（自然科学）/09._課題資料読解８")
    end

    it "uses the position even when the title carries another number" do
      expect(described_class.chapter_dir("/out", "C", 3, "第１回 導入")).to eq("/out/C/03._導入")
    end

    it "keeps a title whose number format it does not know" do
      expect(described_class.chapter_dir("/out", "C", 2, "Lecture 2 Basics")).to eq("/out/C/02._Lecture_2_Basics")
    end

    it "keeps a title that is only a number" do
      expect(described_class.chapter_dir("/out", "C", 4, "第4回")).to eq("/out/C/04._第4回")
    end
  end

  describe ".display_title" do
    it "drops a leading \"NN.\" or \"第N回\"" do
      expect(described_class.display_title("09. 課題資料読解８")).to eq("課題資料読解８")
      expect(described_class.display_title("第10回 ネットワーク①")).to eq("ネットワーク①")
      expect(described_class.display_title("第１回　導入")).to eq("導入")
    end

    it "leaves other titles alone" do
      expect(described_class.display_title("2進法の基礎")).to eq("2進法の基礎")
    end
  end

  describe ".video_filename" do
    it "numbers the sanitized title" do
      expect(described_class.video_filename(2, "Live lesson")).to eq("02_Live_lesson.mp4")
    end
  end

  # The video pipeline finds tests and reports by these suffixes, so they come
  # from the section type, not from how ZEN titled the section.
  describe ".exercise_filename" do
    it "keeps a title that already ends with its kind" do
      expect(described_class.exercise_filename(1, "統計学の世界 確認テスト", "exercise"))
        .to eq("01_統計学の世界_確認テスト.json")
      expect(described_class.exercise_filename(1, "9,課題資料読解８ 確認レポート", "report"))
        .to eq("01_9,課題資料読解８_確認レポート.json")
    end

    it "adds the kind to a title without it" do
      expect(described_class.exercise_filename(2, "小テスト", "exercise")).to eq("02_小テスト_確認テスト.json")
      expect(described_class.exercise_filename(2, "期末課題", "report")).to eq("02_期末課題_確認レポート.json")
    end

    it "names a section titled only by its kind after the kind" do
      expect(described_class.exercise_filename(1, "【確認テスト】", "exercise")).to eq("01_確認テスト.json")
      expect(described_class.exercise_filename(7, "【レポート】", "report")).to eq("07_確認レポート.json")
    end

    it "does not cut a kind word out of the middle of a title" do
      expect(described_class.exercise_filename(1, "レポートの書き方", "report"))
        .to eq("01_レポートの書き方_確認レポート.json")
    end

    it "truncates an over-long title within the filesystem limit and keeps the kind" do
      name = described_class.exercise_filename(1, "あ" * 300, "exercise")
      expect(name.bytesize).to be <= 255
      expect(name).to be_valid_encoding
      expect(name).to end_with("_確認テスト.json")
    end
  end

  describe ".reference_filename" do
    it "builds an indexed, sanitized PDF name" do
      expect(described_class.reference_filename(3, "数字で見る IT革命", 0, 1)).to eq("03_数字で見る_IT革命.pdf")
    end

    it "appends a suffix when a section has multiple references" do
      expect(described_class.reference_filename(1, "教材", 1, 2)).to eq("01_教材_2.pdf")
    end

    it "truncates an over-long multibyte title without exceeding the byte limit or breaking encoding" do
      name = described_class.reference_filename(1, "あ" * 300, 0, 1)
      expect(name.bytesize).to be <= 255
      expect(name).to be_valid_encoding
      expect(name).to start_with("01_")
      expect(name).to end_with(".pdf")
    end
  end
end
