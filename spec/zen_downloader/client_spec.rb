# frozen_string_literal: true

require "spec_helper"

RSpec.describe ZenDownloader::Client do
  let(:config) do
    instance_double(ZenDownloader::Config,
      username: "test@example.com",
      password: "test_password")
  end
  let(:client) { described_class.new(config) }
  let(:mock_browser) { instance_double(Ferrum::Browser) }
  let(:mock_network) { instance_double(Ferrum::Network) }

  before do
    allow(Ferrum::Browser).to receive(:new).and_return(mock_browser)
    allow(mock_browser).to receive(:network).and_return(mock_network)
    allow(mock_network).to receive(:wait_for_idle)
    allow(mock_browser).to receive(:quit)
    allow(mock_browser).to receive(:current_url).and_return("https://www.nnn.ed.nico/")
  end

  describe "#login" do
    let(:email_field) { instance_double(Ferrum::Node) }
    let(:password_field) { instance_double(Ferrum::Node) }
    let(:submit_button) { instance_double(Ferrum::Node) }

    context "when login succeeds" do
      before do
        allow(mock_browser).to receive(:go_to)

        allow(mock_browser).to receive(:at_css).with('input[type="email"], input[name="username"]').and_return(email_field)
        allow(email_field).to receive(:focus).and_return(email_field)
        allow(email_field).to receive(:type)

        allow(mock_browser).to receive(:at_css).with('button[type="submit"]').and_return(submit_button)
        allow(submit_button).to receive(:click)

        allow(mock_browser).to receive(:at_css).with('input[type="password"], input[name="password"]').and_return(password_field)
        allow(password_field).to receive(:focus).and_return(password_field)
        allow(password_field).to receive(:type)

        allow(mock_browser).to receive(:at_css).with("#error-element-password, .ulp-input-error-message, .error-message").and_return(nil)

        title_element = instance_double(Ferrum::Node, text: "ZEN University")
        allow(mock_browser).to receive(:at_css).with("title").and_return(title_element)
        allow(mock_browser).to receive(:body).and_return("<html><body>Content</body></html>")
        allow(mock_browser).to receive(:current_url).and_return("https://www.nnn.ed.nico/")
      end

      it "completes the login flow" do
        page = client.login

        expect(page.title).to eq("ZEN University")
        expect(client).to be_logged_in
      end

      it "enters email and password" do
        expect(email_field).to receive(:type).with("test@example.com")
        expect(password_field).to receive(:type).with("test_password")

        client.login
      end

      it "accesses the ZEN ID auth page directly" do
        expect(mock_browser).to receive(:go_to).with("https://www.nnn.ed.nico/auth/zen_id")

        client.login
      end
    end

    context "when login fails due to invalid credentials" do
      let(:error_element) { instance_double(Ferrum::Node, text: "Wrong email or password") }

      before do
        allow(mock_browser).to receive(:go_to)

        allow(mock_browser).to receive(:at_css).with('input[type="email"], input[name="username"]').and_return(email_field)
        allow(email_field).to receive(:focus).and_return(email_field)
        allow(email_field).to receive(:type)

        allow(mock_browser).to receive(:at_css).with('button[type="submit"]').and_return(submit_button)
        allow(submit_button).to receive(:click)

        allow(mock_browser).to receive(:at_css).with('input[type="password"], input[name="password"]').and_return(password_field)
        allow(password_field).to receive(:focus).and_return(password_field)
        allow(password_field).to receive(:type)

        allow(mock_browser).to receive(:at_css).with("#error-element-password, .ulp-input-error-message, .error-message").and_return(error_element)
      end

      it "raises an authentication error" do
        expect { client.login }
          .to raise_error(ZenDownloader::AuthenticationError, /Wrong email or password/)
      end
    end
  end

  # Chrome aborts a navigation with ERR_NETWORK_CHANGED when network
  # interfaces come and go (e.g. Docker containers starting); a retry passes.
  describe "navigation retry on network change" do
    let(:target_url) { "https://www.nnn.ed.nico/courses/1234" }
    let(:network_changed) { Ferrum::StatusError.new(target_url, "net::ERR_NETWORK_CHANGED") }

    before do
      allow(client).to receive(:logged_in?).and_return(true)
      allow(client).to receive(:sleep)
    end

    it "retries and succeeds when the network changed during navigation" do
      calls = 0
      allow(mock_browser).to receive(:go_to) do
        calls += 1
        raise network_changed if calls == 1
      end

      client.fetch_page(target_url)

      expect(mock_browser).to have_received(:go_to).with(target_url).twice
    end

    it "gives up after the retry limit" do
      allow(mock_browser).to receive(:go_to).and_raise(network_changed)

      expect { client.fetch_page(target_url) }.to raise_error(Ferrum::StatusError)
      expect(mock_browser).to have_received(:go_to)
        .exactly(ZenDownloader::Client::NAVIGATION_ATTEMPTS).times
    end

    it "does not retry other navigation errors" do
      allow(mock_browser).to receive(:go_to)
        .and_raise(Ferrum::StatusError.new(target_url, "net::ERR_NAME_NOT_RESOLVED"))

      expect { client.fetch_page(target_url) }.to raise_error(Ferrum::StatusError)
      expect(mock_browser).to have_received(:go_to).once
    end
  end

  describe "#fetch_page" do
    let(:target_url) { "https://www.nnn.ed.nico/courses/1234/chapters/5678" }

    context "when already logged in" do
      before do
        allow(client).to receive(:logged_in?).and_return(true)
        allow(mock_browser).to receive(:go_to)

        title_element = instance_double(Ferrum::Node, text: "Course Page")
        allow(mock_browser).to receive(:at_css).with("title").and_return(title_element)
        allow(mock_browser).to receive(:body).and_return("<html><body>Content</body></html>")
        allow(mock_browser).to receive(:current_url).and_return(target_url)
      end

      it "fetches the page without logging in again" do
        expect(client).not_to receive(:login)
        page = client.fetch_page(target_url)
        expect(page.title).to eq("Course Page")
      end
    end

    context "when not logged in and session invalid" do
      let(:email_field) { instance_double(Ferrum::Node) }
      let(:password_field) { instance_double(Ferrum::Node) }
      let(:submit_button) { instance_double(Ferrum::Node) }
      let(:mock_cookies) { instance_double(Ferrum::Cookies) }

      before do
        allow(mock_browser).to receive(:go_to)
        allow(mock_browser).to receive(:cookies).and_return(mock_cookies)
        allow(mock_cookies).to receive(:all).and_return({})
        allow(mock_cookies).to receive(:set)

        # session_valid? returns false (user API returns error)
        allow(mock_browser).to receive(:evaluate_async).and_return({ "error" => "Unauthorized" })

        allow(mock_browser).to receive(:at_css).with('input[type="email"], input[name="username"]').and_return(email_field)
        allow(email_field).to receive(:focus).and_return(email_field)
        allow(email_field).to receive(:type)

        allow(mock_browser).to receive(:at_css).with('button[type="submit"]').and_return(submit_button)
        allow(submit_button).to receive(:click)

        allow(mock_browser).to receive(:at_css).with('input[type="password"], input[name="password"]').and_return(password_field)
        allow(password_field).to receive(:focus).and_return(password_field)
        allow(password_field).to receive(:type)

        allow(mock_browser).to receive(:at_css).with("#error-element-password, .ulp-input-error-message, .error-message").and_return(nil)

        title_element = instance_double(Ferrum::Node, text: "Course Page")
        allow(mock_browser).to receive(:at_css).with("title").and_return(title_element)
        allow(mock_browser).to receive(:body).and_return("<html><body>Content</body></html>")
        allow(mock_browser).to receive(:current_url).and_return(target_url)
      end

      it "logs in first then returns the page" do
        page = client.fetch_page(target_url)
        expect(page.title).to eq("Course Page")
      end
    end
  end

  describe "#fetch_course" do
    let(:course_id) { "1146336120" }
    let(:course_data) do
      {
        "course" => {
          "id" => course_id,
          "title" => "法学概論",
          "subject_category" => { "title" => "法学Ⅰ" },
          "chapters" => [
            { "id" => "1146336121", "title" => "第1回 法とは何か" },
            { "id" => "1146336122", "title" => "第2回 憲法の基礎" }
          ]
        }
      }
    end

    before do
      allow(client).to receive(:logged_in?).and_return(true)
      allow(mock_browser).to receive(:evaluate_async).and_return(course_data)
    end

    it "returns a Course object" do
      course = client.fetch_course(course_id)
      expect(course).to be_a(ZenDownloader::Course)
    end

    it "returns course with correct id and title" do
      course = client.fetch_course(course_id)
      expect(course.id).to eq(course_id)
      expect(course.title).to eq("法学Ⅰ")
    end

    it "returns course with chapters" do
      course = client.fetch_course(course_id)
      expect(course.chapters.length).to eq(2)
      expect(course.chapters.first.id).to eq("1146336121")
      expect(course.chapters.first.title).to eq("第1回 法とは何か")
    end
  end

  describe "#fetch_chapter" do
    let(:course_data) do
      { "course" => { "id" => 1, "title" => "情報処理概論 (course)", "subject_category" => { "title" => "情報処理概論" },
                      "chapters" => [{ "id" => 11, "title" => "第1回 導入" }, { "id" => 12, "title" => "第2回 基礎理論" }] } }
    end

    def chapter_data(id, title)
      { "chapter" => { "id" => id, "title" => title, "sections" => [] } }
    end

    before { allow(client).to receive(:logged_in?).and_return(true) }

    # The output directory is numbered by this position, not by the title.
    it "numbers the chapter by its position in the course" do
      allow(mock_browser).to receive(:evaluate_async).and_return(course_data, chapter_data(12, "第2回 基礎理論"))

      chapter = client.fetch_chapter(1, 12)
      expect(chapter.number).to eq(2)
      expect(chapter.course_title).to eq("情報処理概論")
    end

    it "fails when the course does not list the chapter" do
      allow(mock_browser).to receive(:evaluate_async).and_return(course_data, chapter_data(99, "番外編"))

      expect { client.fetch_chapter(1, 99) }.to raise_error(ZenDownloader::Error, /99/)
    end
  end

  describe "#fetch_my_courses" do
    def course_entry(id)
      { "id" => id, "type" => "zen_univ", "title" => "Course #{id}", "selected" => true,
        "progress" => { "total_count" => 15, "passed_count" => 15 } }
    end

    def page(total, *ids)
      { "services" => [{ "total_course_count" => total, "courses" => ids.map { |id| course_entry(id) } }] }
    end

    # Answers each my_courses request by the offset in its URL.
    def stub_pages(pages_by_offset)
      requested = []
      allow(mock_browser).to receive(:evaluate_async) do |script, _timeout|
        offset = script[/offset=(\d+)/, 1].to_i
        requested << offset
        pages_by_offset.fetch(offset)
      end
      requested
    end

    before { allow(client).to receive(:logged_in?).and_return(true) }

    it "returns the enrolled courses from a single page" do
      stub_pages(0 => page(2, 11, 12))

      courses = client.fetch_my_courses
      expect(courses).to all(be_a(ZenDownloader::EnrolledCourse))
      expect(courses.map { |c| [c.id, c.title] }).to eq([[11, "Course 11"], [12, "Course 12"]])
    end

    it "requests further pages until total_course_count courses are collected" do
      requested = stub_pages(
        0 => page(25, *(1..20).to_a),
        20 => page(25, *(21..25).to_a)
      )

      expect(client.fetch_my_courses.map(&:id)).to eq((1..25).to_a)
      expect(requested).to eq([0, 20])
    end

    it "stops at an empty page even if total_course_count was not reached" do
      requested = stub_pages(
        0 => page(30, *(1..20).to_a),
        20 => page(30)
      )

      expect(client.fetch_my_courses.map(&:id)).to eq((1..20).to_a)
      expect(requested).to eq([0, 20])
    end

    it "asks for the zen_univ service" do
      allow(mock_browser).to receive(:evaluate_async).and_return(page(0))

      client.fetch_my_courses
      expect(mock_browser).to have_received(:evaluate_async)
        .with(%r{/v3/dashboard/my_courses\?service=zen_univ&limit=20&offset=0}, anything)
    end
  end

  # API calls rely on the site cookies, which the browser only sends when the
  # fetch runs from a page on the site (not e.g. a file:// slide page).
  describe "API calls after the browser left the site" do
    let(:course_data) { { "course" => { "id" => "1", "title" => "T", "chapters" => [] } } }

    before do
      allow(client).to receive(:logged_in?).and_return(true)
      allow(mock_browser).to receive(:evaluate_async).and_return(course_data)
      allow(mock_browser).to receive(:go_to)
    end

    it "returns to the site before calling the API" do
      allow(mock_browser).to receive(:current_url).and_return("file:///tmp/zen_slides/slides.html")

      client.fetch_course("1")

      expect(mock_browser).to have_received(:go_to).with(ZenDownloader::Client::BASE_URL).ordered
      expect(mock_browser).to have_received(:evaluate_async).ordered
    end

    it "does not navigate when already on the site" do
      client.fetch_course("1")

      expect(mock_browser).not_to have_received(:go_to)
    end
  end

  describe "API errors" do
    before { allow(client).to receive(:logged_in?).and_return(true) }

    it "raises SectionLockedError when the section gate is not open yet" do
      allow(mock_browser).to receive(:evaluate_async).and_return(
        { "error" => { "code" => 403, "message" => "セクションのゲートが開放されていません" } }
      )

      expect { client.fetch_movie_info("c", "ch", "m") }
        .to raise_error(ZenDownloader::SectionLockedError)
    end

    it "raises a plain Error for other API errors" do
      allow(mock_browser).to receive(:evaluate_async).and_return(
        { "error" => { "code" => 403, "message" => "アカウントにログインしてください" } }
      )

      expect { client.fetch_movie_info("c", "ch", "m") }
        .to raise_error(ZenDownloader::Error) { |e| expect(e).not_to be_a(ZenDownloader::SectionLockedError) }
    end
  end

  describe "reference content signatures" do
    let(:reference) { ZenDownloader::Reference.new(title: "Slides", url: "https://example.com/ref") }
    let(:page_info) do
      { "assets" => [], "textLength" => 42,
        "images" => [{ "src" => "https://cdn-private.nnn.ed.nico/a/slide1.png?sig=x", "w" => 1, "h" => 1 }] }
    end
    let(:expected_signature) do
      ZenDownloader::ReferenceRenderer.content_signature(images: page_info["images"], text_length: 42)
    end

    before do
      allow(client).to receive(:logged_in?).and_return(true)
      allow(client).to receive(:navigate)
      allow(client).to receive(:wait_for_page_load)
      allow(client).to receive(:scroll_to_load_lazy_content)
      allow(client).to receive(:build_pdf_from_slides)
      allow(client).to receive(:print_page_to_pdf)
      allow(mock_browser).to receive(:evaluate).and_return(page_info)
    end

    it "computes the signature after loading the whole page, without writing a PDF" do
      expect(client.reference_signature(reference)).to eq(expected_signature)
      expect(client).to have_received(:navigate).with("https://example.com/ref")
      expect(client).to have_received(:scroll_to_load_lazy_content)
      expect(client).not_to have_received(:build_pdf_from_slides)
      expect(client).not_to have_received(:print_page_to_pdf)
    end

    it "gives the signature that rendering compares against" do
      signature = client.reference_signature(reference)
      expect(client.render_reference_to_pdf(reference, "/unused.pdf", skip_signatures: [signature]))
        .to eq([:duplicate, signature])
    end
  end

  describe "#fetch_movie_info caching" do
    let(:movie_id) { "999" }
    let(:movie_data) { { "id" => movie_id, "title" => "M", "videos" => [], "references" => [] } }

    before do
      allow(client).to receive(:logged_in?).and_return(true)
      allow(mock_browser).to receive(:evaluate_async).and_return(movie_data)
    end

    it "fetches a given movie only once across repeated calls" do
      client.fetch_movie_info("c", "ch", movie_id)
      client.fetch_movie_info("c", "ch", movie_id)
      expect(mock_browser).to have_received(:evaluate_async).once
    end

    it "fetches distinct movies separately" do
      other = { "id" => "1000", "title" => "M2", "videos" => [], "references" => [] }
      allow(mock_browser).to receive(:evaluate_async).and_return(movie_data, other)
      client.fetch_movie_info("c", "ch", movie_id)
      client.fetch_movie_info("c", "ch", "1000")
      expect(mock_browser).to have_received(:evaluate_async).twice
    end
  end

  describe "#fetch_image (private)" do
    let(:url) { "https://cdn-private.nnn.ed.nico/cff/abc/def/slide-private.png" }

    it "returns the response body on success" do
      stub_request(:get, url).to_return(status: 200, body: "PNGDATA")
      expect(client.send(:fetch_image, url)).to eq("PNGDATA")
    end

    it "raises an error on a non-success response so a broken image is not written" do
      stub_request(:get, url).to_return(status: 403, body: "denied")
      expect { client.send(:fetch_image, url) }
        .to raise_error(ZenDownloader::Error, /403/)
    end

    it "follows redirects to the final image" do
      final = "https://cdn-private.nnn.ed.nico/final/slide-private.png"
      stub_request(:get, url).to_return(status: 302, headers: { "Location" => final })
      stub_request(:get, final).to_return(status: 200, body: "PNGDATA")
      expect(client.send(:fetch_image, url)).to eq("PNGDATA")
    end

    it "raises a clear error when a redirect has no location header" do
      stub_request(:get, url).to_return(status: 302)
      expect { client.send(:fetch_image, url) }
        .to raise_error(ZenDownloader::Error, /location/i)
    end
  end

  describe "#quit" do
    it "quits the browser and saves cookies" do
      client.send(:start_browser)
      mock_cookies = instance_double(Ferrum::Cookies)
      allow(mock_browser).to receive(:cookies).and_return(mock_cookies)
      allow(mock_cookies).to receive(:all).and_return({})
      expect(mock_browser).to receive(:quit)
      client.quit
    end
  end
end

RSpec.describe ZenDownloader::Course do
  let(:course_data) do
    {
      "course" => {
        "id" => "1146336120",
        "title" => "法学概論",
        "subject_category" => {
          "title" => "法学Ⅰ"
        },
        "chapters" => [
          { "id" => "1146336121", "title" => "第1回 法とは何か" },
          { "id" => "1146336122", "title" => "第2回 憲法の基礎" }
        ]
      }
    }
  end

  describe "#initialize" do
    it "extracts course id from data" do
      course = described_class.new(course_data)
      expect(course.id).to eq("1146336120")
    end

    it "uses subject_category title as the main title" do
      course = described_class.new(course_data)
      expect(course.title).to eq("法学Ⅰ")
    end

    it "falls back to course title when subject_category is missing" do
      data = course_data.dup
      data["course"] = data["course"].dup
      data["course"]["subject_category"] = nil
      course = described_class.new(data)
      expect(course.title).to eq("法学概論")
    end

    it "creates ChapterInfo objects for each chapter" do
      course = described_class.new(course_data)
      expect(course.chapters.length).to eq(2)
      expect(course.chapters).to all(be_a(ZenDownloader::ChapterInfo))
    end
  end
end

RSpec.describe ZenDownloader::ChapterInfo do
  let(:chapter_data) do
    { "id" => "1146336121", "title" => "第1回 法とは何か" }
  end

  describe "#initialize" do
    it "extracts id and title from data" do
      chapter_info = described_class.new(chapter_data)
      expect(chapter_info.id).to eq("1146336121")
      expect(chapter_info.title).to eq("第1回 法とは何か")
    end

    it "exposes the chapter progress" do
      data = chapter_data.merge("progress" => { "total_count" => 2, "passed_count" => 2, "status" => "passed" })
      expect(described_class.new(data).progress).to be_passed
    end
  end
end

RSpec.describe ZenDownloader::ChapterProgress do
  it "parses the counts and status" do
    progress = described_class.new({ "total_count" => 2, "passed_count" => 1, "status" => "ready" })
    expect([progress.status, progress.passed_count, progress.total_count]).to eq(["ready", 1, 2])
  end

  # "passed" is the only finished status observed; ready covers both
  # partly and not-yet-started chapters.
  it "is passed only when the status is passed" do
    expect(described_class.new({ "status" => "passed" })).to be_passed
    expect(described_class.new({ "status" => "ready", "passed_count" => 2, "total_count" => 2 })).not_to be_passed
  end

  it "is not passed when the API sent no progress" do
    expect(described_class.new(nil)).not_to be_passed
  end
end

RSpec.describe ZenDownloader::PageWrapper do
  let(:mock_browser) { instance_double(Ferrum::Browser) }
  let(:page_wrapper) { described_class.new(mock_browser) }

  describe "#title" do
    it "returns the page title" do
      title_element = instance_double(Ferrum::Node, text: "Test Title")
      allow(mock_browser).to receive(:at_css).with("title").and_return(title_element)

      expect(page_wrapper.title).to eq("Test Title")
    end

    it "returns nil when title element is not found" do
      allow(mock_browser).to receive(:at_css).with("title").and_return(nil)

      expect(page_wrapper.title).to be_nil
    end
  end

  describe "#body" do
    it "returns the page body" do
      allow(mock_browser).to receive(:body).and_return("<html><body>Content</body></html>")

      expect(page_wrapper.body).to eq("<html><body>Content</body></html>")
    end
  end

  describe "#url" do
    it "returns the current URL" do
      allow(mock_browser).to receive(:current_url).and_return("https://example.com")

      expect(page_wrapper.url).to eq("https://example.com")
    end
  end
end
