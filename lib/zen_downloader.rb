# frozen_string_literal: true

# Defined first: some files subclass Error at load time.
module ZenDownloader
  class Error < StandardError; end
  class AuthenticationError < Error; end
  # The section is gated until earlier sections of the chapter are completed.
  class SectionLockedError < Error; end
end

require_relative "zen_downloader/version"
require_relative "zen_downloader/config"
require_relative "zen_downloader/reference_renderer"
require_relative "zen_downloader/client"
require_relative "zen_downloader/hls_playlist"
require_relative "zen_downloader/segment_http"
require_relative "zen_downloader/segment_pool"
require_relative "zen_downloader/quiet_cuts"
require_relative "zen_downloader/hls_downloader"
require_relative "zen_downloader/output_layout"
require_relative "zen_downloader/chapter_download_result"
require_relative "zen_downloader/sync"
require_relative "zen_downloader/cli"
