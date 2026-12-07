# frozen_string_literal: true

module ZenDownloader
  # Where downloaded files go and what they are called. The download writes
  # them and the sync command checks them, so both must share these names.
  module OutputLayout
    # Filesystems cap names at 255 bytes; keep the title well under that,
    # leaving room for the index prefix, suffix and extension.
    MAX_TITLE_BYTES = 200

    module_function

    def chapter_dir(output_dir, course_title, chapter_title)
      File.join(output_dir, sanitize_filename(course_title), sanitize_filename(chapter_title))
    end

    # index is the 1-based position in Chapter#video_sections.
    def video_filename(index, title)
      format("%02d_%s.mp4", index, sanitize_filename(title))
    end

    # index is the 1-based position in Chapter#exercise_sections.
    def exercise_filename(index, title)
      format("%02d_%s.json", index, truncate_bytes(sanitize_filename(title), MAX_TITLE_BYTES))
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
