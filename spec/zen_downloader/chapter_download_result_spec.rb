# frozen_string_literal: true

require "spec_helper"

RSpec.describe ZenDownloader::ChapterDownloadResult do
  let(:result) { described_class.new(chapter_id: 42, chapter_title: "第1章") }

  it "identifies the chapter it describes" do
    expect(result.chapter_id).to eq(42)
    expect(result.chapter_title).to eq("第1章")
  end

  it "is complete while no issue has been recorded" do
    expect(result.issues).to be_empty
    expect(result).to be_complete
  end

  it "records issues in order with their section title and detail" do
    result.add_issue(:locked, "授業1")
    result.add_issue(:video_failed, "授業2", "ffmpeg failed (exit code: 1)")

    expect(result).not_to be_complete
    expect(result.issues.map(&:kind)).to eq(%i[locked video_failed])
    expect(result.issues.last.section_title).to eq("授業2")
    expect(result.issues.last.detail).to eq("ffmpeg failed (exit code: 1)")
    expect(result.issues.first.detail).to be_nil
  end

  it "rejects an unknown issue kind so callers can rely on the documented set" do
    expect { result.add_issue(:oops, "x") }.to raise_error(ArgumentError, /oops/)
  end
end
