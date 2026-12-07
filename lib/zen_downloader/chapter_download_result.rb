# frozen_string_literal: true

module ZenDownloader
  # What a chapter download left undone. The download command only prints
  # these, but a caller that runs unattended needs to tell a complete chapter
  # from one that a later run has to pick up again.
  class ChapterDownloadResult
    # kind: one of KINDS. detail: the error message, when there is one.
    Issue = Struct.new(:kind, :section_title, :detail, keyword_init: true)

    KINDS = [
      :locked,              # section gated until earlier sections are done
      :no_archive,          # live lesson whose archive video is not published yet
      :no_hls_url,          # movie whose detail carries no HLS URL
      :video_failed,        # ffmpeg failed to download the video
      :reference_failed,    # rendering a reference PDF failed
      :exercise_failed,     # fetching or saving an exercise/report failed
      :exercise_no_content  # exercise page empty (locked or not attempted yet)
    ].freeze

    attr_reader :chapter_id, :chapter_title, :issues

    def initialize(chapter_id:, chapter_title:)
      @chapter_id = chapter_id
      @chapter_title = chapter_title
      @issues = []
    end

    def add_issue(kind, section_title, detail = nil)
      raise ArgumentError, "Unknown issue kind: #{kind.inspect} (expected one of #{KINDS.join(', ')})" unless KINDS.include?(kind)

      @issues << Issue.new(kind: kind, section_title: section_title, detail: detail)
    end

    def complete?
      @issues.empty?
    end
  end
end
