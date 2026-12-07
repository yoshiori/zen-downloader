# frozen_string_literal: true

require "spec_helper"

RSpec.describe ZenDownloader::OutputLayout do
  describe ".chapter_dir" do
    it "nests sanitized course and chapter titles under the output directory" do
      expect(described_class.chapter_dir("/out", "法学 Ⅰ", "第1回 法/とは"))
        .to eq("/out/法学_Ⅰ/第1回_法_とは")
    end
  end

  describe ".video_filename" do
    it "numbers the sanitized title" do
      expect(described_class.video_filename(2, "Live lesson")).to eq("02_Live_lesson.mp4")
    end
  end

  describe ".exercise_filename" do
    it "numbers the sanitized title" do
      expect(described_class.exercise_filename(1, "確認 テスト")).to eq("01_確認_テスト.json")
    end

    it "truncates an over-long title within the filesystem limit" do
      name = described_class.exercise_filename(1, "あ" * 300)
      expect(name.bytesize).to be <= 255
      expect(name).to be_valid_encoding
      expect(name).to end_with(".json")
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
