# frozen_string_literal: true

module ZenDownloader
  # Where downloaded files go and what they are called. The download writes
  # them and the sync command checks them, so both must share these names.
  module OutputLayout
    # Filesystems cap names at 255 bytes; keep the title well under that,
    # leaving room for the index prefix, suffix and extension.
    MAX_TITLE_BYTES = 200

    # How ZEN numbers a chapter in its title ("09. ", "第1回 "). Only used to
    # drop the number from the name: the number itself comes from the course
    # order, so a format missing here only leaves the title longer.
    TITLE_NUMBER_PREFIX = /\A[[:space:]]*(?:[0-9０-９]+[[:space:]]*[.．]|第[[:space:]]*[0-9０-９]+[[:space:]]*回)[[:space:]]*/

    # File name suffix per exercise section type. The video pipeline finds the
    # tests and reports by these suffixes.
    EXERCISE_KINDS = { "exercise" => "確認テスト", "report" => "確認レポート" }.freeze
    # A title that only names its kind, e.g. "【確認テスト】".
    BRACKETED_KIND = /【(?:確認テスト|確認レポート|レポート)】/
    TRAILING_KIND = /[[:space:]_]*(?:確認テスト|確認レポート)\z/

    module_function

    # Contract with the video pipeline: "<course>/NN._<title>", where NN is the
    # chapter's 1-based position in the course, whatever ZEN calls it.
    def chapter_dir(output_dir, course_title, number, chapter_title)
      name = format("%02d._%s", number, sanitize_filename(display_title(chapter_title)))
      File.join(output_dir, sanitize_filename(course_title), name)
    end

    # The chapter title without ZEN's own number; the whole title when that
    # would leave nothing.
    def display_title(chapter_title)
      stripped = strip_spaces(chapter_title.sub(TITLE_NUMBER_PREFIX, ""))
      stripped.empty? ? strip_spaces(chapter_title) : stripped
    end

    # String#strip leaves the full-width space ZEN titles use.
    def strip_spaces(str)
      str.gsub(/\A[[:space:]]+|[[:space:]]+\z/, "")
    end

    # index is the 1-based position in Chapter#video_sections.
    def video_filename(index, title)
      format("%02d_%s.mp4", index, sanitize_filename(title))
    end

    # index is the 1-based position in Chapter#exercise_sections;
    # resource_type is the section's ("exercise" or "report").
    def exercise_filename(index, title, resource_type)
      kind = EXERCISE_KINDS.fetch(resource_type)
      name = strip_spaces(title.gsub(BRACKETED_KIND, "").sub(TRAILING_KIND, ""))
      name = truncate_bytes(sanitize_filename(name), MAX_TITLE_BYTES)
      name.empty? ? format("%02d_%s.json", index, kind) : format("%02d_%s_%s.json", index, name, kind)
    end

    def reference_filename(index, title, ref_index, ref_count)
      suffix = ref_count > 1 ? "_#{ref_index + 1}" : ""
      title = truncate_bytes(sanitize_filename(title), MAX_TITLE_BYTES)
      format("%02d_%s%s.pdf", index, title, suffix)
    end

    # Truncate to at most max_bytes without splitting a multibyte character.
    def truncate_bytes(str, max_bytes)
      return str if str.bytesize <= max_bytes

      str.byteslice(0, max_bytes).scrub("")
    end

    def sanitize_filename(name)
      name.gsub(/[\/\\:*?"<>|]/, "_").gsub(/\s+/, "_")
    end
  end
end
