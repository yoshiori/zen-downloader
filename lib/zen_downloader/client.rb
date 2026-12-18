# frozen_string_literal: true

require "ferrum"
require "fileutils"
require "json"
require "net/http"
require "tmpdir"

module ZenDownloader
  class Client
    BASE_URL = "https://www.nnn.ed.nico"
    API_URL = "https://api.nnn.ed.nico"
    # Safety cap so a page that never stops growing can't loop forever.
    MAX_LAZY_SCROLLS = 50
    # Cap on redirect hops when downloading a slide image.
    MAX_IMAGE_REDIRECTS = 5
    # Per-request network timeout (seconds) for image downloads.
    IMAGE_HTTP_TIMEOUT = 10
    # The API answers 403 with this message for a section that is not unlocked
    # yet; the same 403 code is also used for "please log in".
    SECTION_LOCKED_MESSAGE = "セクションのゲートが開放されていません"
    # Chrome aborts a navigation with this error when network interfaces come
    # and go (e.g. Docker containers starting); the next attempt usually passes.
    NETWORK_CHANGED_ERROR = "ERR_NETWORK_CHANGED"
    NAVIGATION_ATTEMPTS = 3
    NAVIGATION_RETRY_WAIT = 2
    MY_COURSES_PAGE_SIZE = 20

    def initialize(config)
      @config = config
      @browser = nil
      @logged_in = false
    end

    def login
      start_browser

      # Step 1: Access ZEN ID login page directly
      navigate("#{BASE_URL}/auth/zen_id")
      wait_for_page_load

      # Step 2: Submit email (first step of Auth0 Universal Login)
      email_field = wait_for_element('input[type="email"], input[name="username"]')
      raise Error, "Email field not found" unless email_field

      email_field.focus.type(@config.username)
      submit_button = @browser.at_css('button[type="submit"]')
      submit_button.click
      wait_for_page_load

      # Step 3: Submit password (second step)
      password_field = wait_for_element('input[type="password"], input[name="password"]')
      raise Error, "Password field not found" unless password_field

      password_field.focus.type(@config.password)
      submit_button = @browser.at_css('button[type="submit"]')
      submit_button.click
      wait_for_page_load

      # Check for authentication error
      check_authentication_error

      # Step 4: Login successful
      @logged_in = true
      current_page
    end

    def fetch_page(url)
      ensure_logged_in
      get_page(url)
    end

    # Pages through the dashboard listing until total_course_count courses are
    # collected; an empty page ends it early so a wrong total cannot loop forever.
    def fetch_my_courses
      ensure_logged_in

      courses = []
      loop do
        data = fetch_api("/v3/dashboard/my_courses?service=zen_univ&limit=#{MY_COURSES_PAGE_SIZE}&offset=#{courses.length}")
        services = data["services"] || []
        page = services.flat_map { |service| service["courses"] || [] }
        break if page.empty?

        courses.concat(page.map { |c| EnrolledCourse.new(c) })
        break if courses.length >= services.sum { |service| service["total_course_count"].to_i }
      end
      courses
    end

    def fetch_course(course_id)
      ensure_logged_in

      data = fetch_api("/v2/material/courses/#{course_id}?revision=1")
      Course.new(data)
    end

    def fetch_chapter(course_id, chapter_id)
      ensure_logged_in

      # Fetch course info to get course title
      course_data = fetch_api("/v2/material/courses/#{course_id}?revision=1")
      course = course_data["course"]

      # Use subject_category title (e.g., "法学Ⅰ") as the main course name
      course_title = course.dig("subject_category", "title") || course["title"]

      data = fetch_api("/v2/material/courses/#{course_id}/chapters/#{chapter_id}?revision=1")
      Chapter.new(data, course_id, course_title, number: chapter_number(course, data["chapter"]["id"]))
    end

    # Memoized: a movie is fetched once per run even though both the video
    # and reference phases ask for it.
    def fetch_movie_info(course_id, chapter_id, movie_id)
      ensure_logged_in

      (@movie_info_cache ||= {})[movie_id] ||= begin
        data = fetch_api("/v2/material/courses/#{course_id}/chapters/#{chapter_id}/movies/#{movie_id}?revision=1")
        MovieInfo.new(data)
      end
    end

    def fetch_lesson(course_id, chapter_id, lesson_id)
      ensure_logged_in

      (@lesson_cache ||= {})[lesson_id] ||= begin
        data = fetch_api("/v1/n_school/courses/#{course_id}/chapters/#{chapter_id}/lessons/#{lesson_id}?revision=1")
        Lesson.new(data)
      end
    end

    # Exercise / report content is server-rendered into the page at
    # section.content_url (no JSON API is exposed for it). We navigate to the
    # page and pull the kokuban-init JSON plus the SSR'd question DOM.
    def fetch_exercise(section)
      ensure_logged_in
      start_browser
      navigate(section.content_url)
      wait_for_page_load

      data = @browser.evaluate(<<~JS)
        (() => {
          const initEl = document.getElementById('kokuban-init');
          const init = initEl ? JSON.parse(initEl.textContent) : null;
          const statementEl = document.querySelector('section.exercise > div.statement');
          const items = Array.from(document.querySelectorAll('section.exercise > ul > li.exercise-item')).map(li => {
            const type = li.dataset.type || null;
            const badgeEl = li.querySelector('.shoumon-badge');
            const badge = badgeEl ? (badgeEl.getAttribute('data-testid') || null) : null;

            // The form-field name carries the question id. For 'word' (text)
            // and 'essay' (textarea) types the id only lives in kokuban-init,
            // so we fall back to that when the SSR'd input has no name.
            const nameInput = li.querySelector('input[name], textarea[name]');
            const id = nameInput ? nameInput.getAttribute('name') : null;

            const choices = Array.from(li.querySelectorAll('.choice-options__option')).map(opt => {
              const input = opt.querySelector('input');
              const label = opt.querySelector('.choice-options__option__value');
              return {
                value: input ? input.getAttribute('value') : null,
                text: label ? label.innerText.trim() : null,
                html: label ? label.innerHTML.trim() : null
              };
            });

            const textarea = li.querySelector('textarea');
            const textInput = li.querySelector('input[type="text"].answers');
            const explanationEl = li.querySelector('div.explanation');

            return {
              id: id,
              type: type,
              badge: badge,
              choices: choices,
              textarea_value: textarea ? textarea.value : null,
              text_input_value: textInput ? textInput.value : null,
              explanation_text: explanationEl ? explanationEl.innerText.trim() : null,
              explanation_html: explanationEl ? explanationEl.innerHTML.trim() : null
            };
          });
          return {
            init: init,
            statement_text: statementEl ? statementEl.innerText.trim() : null,
            statement_html: statementEl ? statementEl.innerHTML.trim() : null,
            items: items
          };
        })()
      JS

      Exercise.new(section: section, page_data: data)
    end

    # Reference material lives in different places depending on section type.
    def fetch_section_references(course_id, chapter_id, section)
      case section.resource_type
      when "movie"
        fetch_movie_info(course_id, chapter_id, section.id).references
      when "lesson"
        fetch_lesson(course_id, chapter_id, section.id).references
      else
        []
      end
    end

    # Render a reference page to a PDF, picking the strategy that fits the
    # page (slide deck vs HTML document).
    #
    # Returns [result, signature] where result is :slides, :html, or :duplicate.
    # When the page's content signature is in skip_signatures, rendering is
    # skipped (the same document is often linked from every section of a
    # chapter); the caller can collect signatures to dedupe across sections.
    def render_reference_to_pdf(reference, output_path, skip_signatures: [])
      info, signature = open_reference_page(reference)
      return [:duplicate, signature] if skip_signatures.include?(signature)

      type = ReferenceRenderer.detect_type(
        asset_urls: info["assets"],
        images: info["images"],
        text_length: info["textLength"]
      )

      if type == :slides && !info["images"].empty?
        build_pdf_from_slides(info["images"], output_path)
      else
        print_page_to_pdf(output_path)
        type = :html
      end

      [type, signature]
    end

    # The content signature render_reference_to_pdf would compute, without
    # writing anything: lets a re-run learn what an already saved PDF holds.
    def reference_signature(reference)
      open_reference_page(reference).last
    end

    def logged_in?
      @logged_in
    end

    def quit
      if @browser
        save_cookies
        @browser.quit
      end
      @browser = nil
    end

    def save_cookies
      return unless @browser

      cookies = @browser.cookies.all.values.map(&:to_h)
      File.write(cookie_file, JSON.dump(cookies))
    end

    def load_cookies
      return unless File.exist?(cookie_file)

      cookies = JSON.parse(File.read(cookie_file))
      cookies.each do |cookie|
        @browser.cookies.set(
          name: cookie["name"],
          value: cookie["value"],
          domain: cookie["domain"],
          path: cookie["path"] || "/",
          expires: cookie["expires"],
          secure: cookie["secure"],
          httponly: cookie["httpOnly"]
        )
      rescue StandardError
        # Ignore invalid cookies
      end
    end

    def cookie_file
      File.join(session_dir, "cookies.json")
    end

    def current_page
      PageWrapper.new(@browser)
    end

    private

    # The chapter's position in the course listing names its directory.
    def chapter_number(course, chapter_id)
      index = Array(course["chapters"]).index { |c| c["id"].to_s == chapter_id.to_s }
      return index + 1 if index

      raise Error, "Chapter #{chapter_id} is not listed in course #{course['id']}, so its number is unknown. " \
                   "Download it through the course URL, or check that the chapter URL belongs to that course."
    end

    def ensure_logged_in
      return if logged_in?

      if session_valid?
        @logged_in = true
        return
      end

      login
    end

    def session_valid?
      start_browser
      load_cookies
      navigate(BASE_URL)
      wait_for_page_load

      # Try to fetch user info - if it succeeds, session is valid
      result = @browser.evaluate_async(%(
        fetch("#{API_URL}/v1/users?revision=2", {
          credentials: "include"
        })
        .then(response => response.json())
        .then(data => arguments[0](data))
        .catch(err => arguments[0]({error: err.message}));
      ), 10)

      # If we get user data (not an error), session is valid
      result.is_a?(Hash) && (result["id"] || result["zane_user_id"]) && !result["error"]
    rescue StandardError
      false
    end

    def fetch_api(path)
      start_browser
      return_to_site

      result = @browser.evaluate_async(%(
        fetch("#{API_URL}#{path}", {
          credentials: "include"
        })
        .then(response => response.json())
        .then(data => arguments[0](data))
        .catch(err => arguments[0]({error: err.message}));
      ), 15)

      raise_api_error(result["error"]) if result.is_a?(Hash) && result["error"]

      result
    end

    def raise_api_error(error)
      message = "API error: #{error}"
      raise SectionLockedError, message if error.is_a?(Hash) && error["message"] == SECTION_LOCKED_MESSAGE

      raise Error, message
    end

    # The API only sees the session cookies when fetch runs from a page on the
    # site. Building slide PDFs leaves the browser on a file:// page, and an API
    # call from there is rejected with 403 "please log in".
    def return_to_site
      return if @browser.current_url.to_s.start_with?(BASE_URL)

      navigate(BASE_URL)
      wait_for_page_load
    end

    def start_browser
      return if @browser

      @browser = Ferrum::Browser.new(
        headless: true,
        timeout: 30,
        window_size: [1920, 1080],
        browser_options: {
          "user-data-dir" => session_dir
        }
      )
    end

    def session_dir
      dir = File.expand_path("~/.zen-downloader/session")
      FileUtils.mkdir_p(dir)
      dir
    end

    def get_page(url)
      start_browser
      navigate(url)
      wait_for_page_load
      current_page
    end

    def navigate(url)
      attempts = 0
      begin
        attempts += 1
        @browser.go_to(url)
      rescue Ferrum::StatusError => e
        raise unless e.message.include?(NETWORK_CHANGED_ERROR) && attempts < NAVIGATION_ATTEMPTS

        warn "Network changed while opening #{url}; retrying (#{attempts}/#{NAVIGATION_ATTEMPTS - 1})..."
        sleep NAVIGATION_RETRY_WAIT
        retry
      end
    end

    def wait_for_page_load
      sleep 0.5
      @browser.network.wait_for_idle(timeout: 10)
    rescue Ferrum::TimeoutError
      # Continue even if network doesn't fully idle
    end

    # Reference pages lazy-load their images; scroll until the page stops
    # growing so every image is triggered regardless of document length.
    def scroll_to_load_lazy_content
      MAX_LAZY_SCROLLS.times do
        last_y = @browser.evaluate("window.scrollY")
        @browser.execute("window.scrollBy(0, window.innerHeight)")
        sleep 0.3
        break if @browser.evaluate("window.scrollY") == last_y
      end
      @browser.execute("window.scrollTo(0, 0)")
      sleep 0.5
    rescue Ferrum::Error => e
      # Best effort: render whatever loaded. Surface the browser error but
      # let unexpected (non-Ferrum) errors propagate instead of hiding them.
      warn "Warning: scrolling the reference page failed: #{e.message}"
    end

    # Snapshot the rendered reference page: its asset URLs, the private slide
    # images (with natural dimensions), and how much body text it carries.
    # Returns [page_info, content_signature] once the lazy content is loaded.
    def open_reference_page(reference)
      ensure_logged_in
      start_browser

      navigate(reference.url)
      wait_for_page_load
      scroll_to_load_lazy_content

      info = collect_reference_page_info
      signature = ReferenceRenderer.content_signature(
        images: info["images"],
        text_length: info["textLength"]
      )
      [info, signature]
    end

    def collect_reference_page_info
      @browser.evaluate(<<~JS)
        (() => ({
          assets: Array.from(document.querySelectorAll('script[src],link[href]'))
                       .map(e => e.src || e.href),
          images: Array.from(document.querySelectorAll('img'))
                       .map(i => ({ src: i.currentSrc || i.src, w: i.naturalWidth, h: i.naturalHeight }))
                       .filter(o => /cdn-private\\.nnn\\.ed\\.nico/.test(o.src)),
          textLength: document.body.innerText.length
        }))()
      JS
    end

    # Download each slide image and lay them out one-per-page for print-to-PDF.
    def build_pdf_from_slides(images_info, output_path)
      Dir.mktmpdir("zen_slides") do |tmp|
        images = images_info.each_with_index.map do |img, i|
          path = File.join(tmp, format("%03d.png", i + 1))
          File.binwrite(path, fetch_image(img["src"]))
          { path: path, w: img["w"], h: img["h"] }
        end

        html_path = File.join(tmp, "slides.html")
        File.write(html_path, ReferenceRenderer.build_slide_html(images))
        navigate("file://#{html_path}")
        sleep 0.5

        w = images.first[:w]
        h = images.first[:h]
        @browser.pdf(
          path: output_path,
          paper_width: w / 96.0,
          paper_height: h / 96.0,
          margin_top: 0, margin_bottom: 0, margin_left: 0, margin_right: 0,
          print_background: true,
          prefer_css_page_size: true
        )
      end
    end

    # Download a slide image, following redirects and failing loudly instead
    # of writing an error body (e.g. a 403/404 page) to disk and producing a
    # corrupt PDF.
    def fetch_image(url)
      uri = URI(url)
      response = nil

      MAX_IMAGE_REDIRECTS.times do
        response = Net::HTTP.start(uri.host, uri.port,
                                   use_ssl: uri.scheme == "https",
                                   open_timeout: IMAGE_HTTP_TIMEOUT,
                                   read_timeout: IMAGE_HTTP_TIMEOUT) do |http|
          http.get(uri.request_uri)
        end
        break unless response.is_a?(Net::HTTPRedirection)

        location = response["location"]
        raise Error, "Redirected without a location header: #{uri}" unless location

        uri = URI.join(uri, location)
      end

      unless response.is_a?(Net::HTTPSuccess)
        raise Error, "Failed to download image (HTTP #{response.code}): #{url}"
      end

      response.body
    end

    # Capture the current page as an A4 PDF (for HTML document references).
    def print_page_to_pdf(output_path)
      @browser.pdf(
        path: output_path,
        paper_width: 8.27,
        paper_height: 11.69,
        margin_top: 0.4, margin_bottom: 0.4, margin_left: 0.4, margin_right: 0.4,
        print_background: true
      )
    end

    def wait_for_element(selector, timeout: 10)
      start_time = Time.now
      loop do
        element = @browser.at_css(selector)
        return element if element

        raise Error, "Element not found: #{selector}" if Time.now - start_time > timeout

        sleep 0.2
      end
    end

    def check_authentication_error
      error_element = @browser.at_css("#error-element-password, .ulp-input-error-message, .error-message")
      return unless error_element

      error_message = error_element.text.strip
      raise AuthenticationError, error_message unless error_message.empty?
    end
  end

  class PageWrapper
    def initialize(browser)
      @browser = browser
    end

    def title
      @browser.at_css("title")&.text
    end

    def body
      @browser.body
    end

    def url
      @browser.current_url
    end
  end

  class Course
    attr_reader :id, :title, :chapters

    def initialize(data)
      course = data["course"]
      @id = course["id"]
      @title = course.dig("subject_category", "title") || course["title"]
      @chapters = course["chapters"].map { |c| ChapterInfo.new(c) }
    end
  end

  class ChapterInfo
    attr_reader :id, :title, :progress

    def initialize(data)
      @id = data["id"]
      @title = data["title"]
      @progress = ChapterProgress.new(data["progress"])
    end
  end

  # The learner's progress through a chapter, as listed in the course.
  class ChapterProgress
    # Only "passed" has been observed to mean finished (videos watched, tests
    # and report done); unfinished chapters report "ready".
    PASSED_STATUS = "passed"

    attr_reader :status, :passed_count, :total_count

    def initialize(data)
      data ||= {}
      @status = data["status"]
      @passed_count = data["passed_count"]
      @total_count = data["total_count"]
    end

    def passed?
      @status == PASSED_STATUS
    end
  end

  # A course the user is enrolled in, from the dashboard listing.
  class EnrolledCourse
    attr_reader :id, :title

    def initialize(data)
      @id = data["id"]
      @title = data["title"]
    end
  end

  class Chapter
    # number: 1-based position of the chapter in its course.
    attr_reader :id, :title, :course_id, :course_title, :number, :sections

    def initialize(data, course_id, course_title = nil, number: nil)
      @course_id = course_id
      @course_title = course_title
      @number = number
      @data = data
      chapter = data["chapter"]
      @id = chapter["id"]
      @title = chapter["title"]
      @sections = chapter["sections"].map { |s| Section.new(s) }
    end

    def movies
      @sections.select(&:movie?)
    end

    # Sections downloaded as video: on-demand movies plus archived live
    # lessons, in chapter order (their position gives the file number).
    def video_sections
      @sections.select { |s| s.movie? || s.lesson? }
    end

    # Sections whose detail can carry downloadable reference material.
    def reference_sections
      @sections.select { |s| %w[movie lesson].include?(s.resource_type) }
    end

    # Sections that hold a confirmation exercise or report (which we save as
    # JSON alongside the videos and reference PDFs).
    def exercise_sections
      @sections.select { |s| %w[exercise report].include?(s.resource_type) }
    end
  end

  class Section
    attr_reader :id, :title, :resource_type, :length, :content_url, :broadcast_status

    def initialize(data)
      @id = data["id"]
      @title = data["title"]
      @resource_type = data["resource_type"]
      @length = data["length"]
      @content_url = data["content_url"]
      @broadcast_status = data["broadcast_status"]
      @content_available = data["content_available"]
    end

    # Only an explicit false counts: older API payloads omit the key.
    def content_unavailable?
      @content_available == false
    end

    def movie?
      @resource_type == "movie"
    end

    def lesson?
      @resource_type == "lesson"
    end

    def formatted_length
      return nil unless @length

      minutes = @length / 60
      seconds = @length % 60
      format("%d:%02d", minutes, seconds)
    end
  end

  # A single downloadable reference material (slide deck or HTML document).
  class Reference
    attr_reader :title, :url

    def initialize(title:, url:)
      @title = title
      @url = url
    end
  end

  # A "lesson" section (archived live class). Fetched from the n_school API,
  # which nests everything under a "lesson" key and exposes references as
  # { "title", "content_url" } entries.
  class Lesson
    ARCHIVED_STATUS = "archive"

    attr_reader :id, :title, :references, :length, :broadcast_status, :hls_url, :start_offset

    def initialize(data)
      lesson = data["lesson"]
      @id = lesson["id"]
      @title = lesson["title"]
      # The recording starts before and ends after the scheduled lesson, so the
      # archive duration is what ffmpeg will actually download.
      @length = lesson.dig("archive", "second") || lesson["length"]
      @broadcast_status = lesson["broadcast_status"]
      @hls_url = extract_archive_hls_url(lesson)
      # Seconds of lead-in before the lecture; the official player starts here.
      @start_offset = extract_start_offset(lesson)
      @references = (lesson["references"] || []).map do |ref|
        Reference.new(title: ref["title"] || @title, url: ref["content_url"])
      end
    end

    private

    # Only an archived lesson can be replayed; before, during, or right after
    # the broadcast there is no video to fetch yet.
    def extract_archive_hls_url(lesson)
      return nil unless @broadcast_status == ARCHIVED_STATUS

      url = lesson.dig("archive", "url", "hls")
      url.nil? || url.empty? ? nil : url
    end

    def extract_start_offset(lesson)
      seconds = Float(lesson.dig("archive", "start_offset"), exception: false)
      return 0 unless seconds&.finite? && seconds.positive?

      seconds.floor
    end
  end

  # An exercise (確認テスト) or report (確認レポート). Both share the same
  # SSR'd page structure: a kokuban-init script tag (metadata + user answers)
  # plus a section.exercise block containing statement, choices and any
  # explanation.
  class Exercise
    attr_reader :section, :init, :statement_text, :statement_html, :questions

    def initialize(section:, page_data:)
      @section = section
      page_data ||= {}
      @init = page_data["init"] || {}
      @statement_text = page_data["statement_text"]
      @statement_html = page_data["statement_html"]
      @questions = build_questions(page_data["items"] || [])
    end

    def material_meta
      @init["materialMeta"] || {}
    end

    def learning_material_code
      material_meta["learningMaterialCode"]
    end

    def material_type
      material_meta["type"]
    end

    def title
      material_meta["title"] || @section.title
    end

    def empty?
      @statement_text.nil? && @statement_html.nil? && @questions.empty?
    end

    def to_h
      {
        "id" => @section.id,
        "title" => @section.title,
        "resource_type" => @section.resource_type,
        "material_type" => material_type,
        "learning_material_code" => learning_material_code,
        "url" => @section.content_url,
        "passed" => @init.dig("userContext", "passed"),
        "history" => @init.dig("userContext", "history"),
        "statement_text" => @statement_text,
        "statement_html" => @statement_html,
        "questions" => @questions
      }
    end

    private

    def presence(value)
      value unless value.nil? || (value.respond_to?(:empty?) && value.empty?)
    end

    def build_questions(items)
      answers = @init.dig("userContext", "answers") || {}
      answer_pairs = answers.to_a # ordered: [[id, {answering, isCorrect}], ...]

      items.each_with_index.map do |item, idx|
        id = item["id"] || answer_pairs.dig(idx, 0)
        # Look the answer up strictly by id. Don't fall back to the idx-th
        # answer: an unanswered question carries an id that isn't in `answers`,
        # and the index fallback would mis-attribute another question's answer.
        # (When id itself came from answer_pairs[idx][0], answers[id] already
        # equals answer_pairs[idx][1], so no fallback is needed.)
        answer = answers[id] || {}
        # Empty strings are truthy in Ruby, so we can't use `||` here: an empty
        # SSR'd textarea/input would otherwise mask the submitted answer that
        # kokuban-init carries.
        user_answer = case item["type"]
                      when "essay" then presence(item["textarea_value"]) || answer["answering"]
                      when "word"  then presence(item["text_input_value"]) || answer["answering"]
                      else answer["answering"]
                      end
        {
          "id" => id,
          "type" => item["type"],
          "badge" => item["badge"],
          "is_correct" => answer["isCorrect"],
          "user_answer" => user_answer,
          "choices" => item["choices"] || [],
          "explanation_text" => item["explanation_text"],
          "explanation_html" => item["explanation_html"]
        }
      end
    end
  end

  class MovieInfo
    attr_reader :id, :title, :length, :hls_url, :references

    def initialize(data)
      @id = data["id"]
      @title = data["title"]
      @length = data["length"]
      @hls_url = extract_hls_url(data)
      @references = extract_references(data)
    end

    def formatted_length
      return nil unless @length

      minutes = @length / 60
      seconds = @length % 60
      format("%d:%02d", minutes, seconds)
    end

    private

    def extract_hls_url(data)
      videos = data["videos"]
      return nil unless videos&.any?

      video = videos.first
      video.dig("files", "hls", "url")
    end

    # The movie reference schema groups one or more URLs under "content_urls".
    def extract_references(data)
      (data["references"] || []).flat_map do |ref|
        urls = ref["content_urls"] || Array(ref["content_url"])
        urls.compact.map { |url| Reference.new(title: @title, url: url) }
      end
    end
  end
end
