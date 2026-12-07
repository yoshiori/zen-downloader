# frozen_string_literal: true

require_relative "zen_downloader/version"
require_relative "zen_downloader/config"
require_relative "zen_downloader/reference_renderer"
require_relative "zen_downloader/client"
require_relative "zen_downloader/output_layout"
require_relative "zen_downloader/chapter_download_result"
require_relative "zen_downloader/sync"
require_relative "zen_downloader/cli"

module ZenDownloader
  class Error < StandardError; end
  class AuthenticationError < Error; end
  # The section is gated until earlier sections of the chapter are completed.
  class SectionLockedError < Error; end
end
