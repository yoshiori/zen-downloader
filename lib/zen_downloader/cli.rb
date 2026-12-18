# frozen_string_literal: true

require "thor"
require "fileutils"
require "json"
require "tty-progressbar"
require "unicode/display_width"

module ZenDownloader
  class CLI < Thor
    TRIM_LESSONS_DESC = "Cut the silent lead-in, the break and the trailing silence of live lesson archives " \
                        "(use --no-trim-lessons to keep the whole recording)"

    desc "version", "Show version"
    def version
      puts "zen-downloader #{VERSION}"
    end

    desc "login", "Login to Zen University"
    def login
      config = Config.new
      client = Client.new(config)
      client.login
      puts "Login successful!"
    rescue Error => e
      puts "Error: #{e.message}"
      exit 1
    ensure
      client&.quit
    end

    desc "fetch URL", "Fetch a ZEN Study page"
    def fetch(url)
      config = Config.new
      client = Client.new(config)
      page = client.fetch_page(url)
      puts "Title: #{page.title}"
      puts page.body
    rescue Error => e
      puts "Error: #{e.message}"
      exit 1
    ensure
      client&.quit
    end

    desc "list URL", "List videos in a chapter or course"
    def list(url)
      config = Config.new
      client = Client.new(config)

      parsed = parse_url(url)

      case parsed[:type]
      when :course
        list_course(client, parsed[:course_id])
      when :chapter
        list_chapter(client, parsed[:course_id], parsed[:chapter_id])
      end
    rescue Error => e
      puts "Error: #{e.message}"
      exit 1
    ensure
      client&.quit
    end

    desc "verify", "Verify session status and cookie persistence"
    def verify
      config = Config.new
      client = Client.new(config)

      puts "Checking session validity..."
      valid = client.send(:session_valid?)
      puts "Session valid: #{valid}"

      if valid
        puts "\nSession is valid. No login needed."
      else
        puts "\nSession is invalid. Checking cookies in browser..."
        cookies = client.instance_variable_get(:@browser)&.cookies&.all || {}
        puts "Cookies in memory: #{cookies.keys}"
        auth_cookies = cookies.select { |name, _| name.to_s.include?("auth") || name.to_s.include?("session") || name.to_s.include?("zane") }
        puts "Auth cookies: #{auth_cookies.keys}"
      end
    rescue Error => e
      puts "Error: #{e.message}"
      exit 1
    ensure
      client&.quit
    end

    desc "download URL", "Download all videos from a chapter or course"
    option :output, aliases: "-o", desc: "Output directory"
    option :parallel, aliases: "-p", type: :numeric, default: 6, desc: "Number of parallel downloads"
    option :references, type: :boolean, default: true,
                        desc: "Download lesson/movie reference materials as PDF (use --no-references to skip)"
    option :references_only, type: :boolean, default: false,
                            desc: "Download only reference PDFs (skip videos)"
    option :exercises, type: :boolean, default: true,
                       desc: "Save confirmation exercises/reports as JSON (use --no-exercises to skip)"
    option :trim_lessons, type: :boolean, default: true, desc: TRIM_LESSONS_DESC
    def download(url)
      config = Config.new
      client = Client.new(config)

      parsed = parse_url(url)
      output_dir = options[:output] || config.download_dir
      output_dir = File.expand_path(output_dir)
      parallel_count = options[:parallel]

      case parsed[:type]
      when :course
        download_course(client, parsed[:course_id], output_dir, parallel_count)
      when :chapter
        download_chapter(client, parsed[:course_id], parsed[:chapter_id], output_dir, parallel_count)
      end
    rescue Error => e
      puts "Error: #{e.message}"
      exit 1
    ensure
      client&.quit
    end

    desc "sync", "Download every finished chapter of the enrolled courses and mark the verified ones complete"
    long_desc <<~DESC
      Downloads videos, reference PDFs and exercises of each chapter whose progress
      is "passed" and whose directory has no #{Sync::MARKER_FILENAME} yet, verifies
      the files and writes the marker. Exits 1 when any chapter could not be completed.
    DESC
    option :output, aliases: "-o", desc: "Output directory"
    option :parallel, aliases: "-p", type: :numeric, default: 6, desc: "Number of parallel downloads"
    option :dry_run, type: :boolean, default: false, desc: "Only list the chapters that would be downloaded"
    option :trim_lessons, type: :boolean, default: true, desc: TRIM_LESSONS_DESC
    def sync
      config = Config.new
      client = Client.new(config)
      output_dir = File.expand_path(options[:output] || config.download_dir)
      download = lambda do |chapter|
        download_fetched_chapter(client, chapter, output_dir, options[:parallel],
                                 references: true, references_only: false, exercises: true,
                                 trim_lessons: options.fetch(:trim_lessons, true))
      end

      report = Sync.new(client: client, output_dir: output_dir, download: download).run(dry_run: options[:dry_run])
      exit 1 unless report.success?
    rescue StandardError => e
      # Per-chapter errors are handled inside Sync, so this is a failure before
      # any chapter work: config, browser start, login or the course listing.
      puts "Error: sync aborted before downloading anything: #{e.class}: #{e.message}"
      puts SYNC_ABORT_HINT
      exit 1
    ensure
      client&.quit
    end

    default_task :version

    SYNC_ABORT_HINT = "Check ~/.zen-downloader.yml (username, password, download_dir), that Chrome can start " \
                      "and www.nnn.ed.nico is reachable; `zen-downloader login` tests the login on its own."

    private

    def parse_url(url)
      if (match = url.match(%r{/courses/(\d+)/chapters/(\d+)}))
        { type: :chapter, course_id: match[1], chapter_id: match[2] }
      elsif (match = url.match(%r{/courses/(\d+)}))
        { type: :course, course_id: match[1] }
      else
        raise Error, "Invalid URL: #{url}"
      end
    end

    def list_course(client, course_id)
      course = client.fetch_course(course_id)

      puts "Course: #{course.title}"
      puts "=" * 50
      course.chapters.each_with_index do |chapter, i|
        puts "#{i + 1}. #{chapter.title}"
        puts "   ID: #{chapter.id}"
      end
    end

    def list_chapter(client, course_id, chapter_id)
      chapter = client.fetch_chapter(course_id, chapter_id)

      puts "Course: #{chapter.course_title}"
      puts "Chapter: #{chapter.title}"
      puts "=" * 50
      chapter.movies.each_with_index do |movie, i|
        puts "#{i + 1}. #{movie.title} (#{movie.formatted_length})"
        puts "   ID: #{movie.id}"
      end
    end

    # Returns one ChapterDownloadResult per chapter, in course order.
    def download_course(client, course_id, output_dir, parallel_count)
      course = client.fetch_course(course_id)

      puts "Course: #{course.title}"
      puts "Chapters: #{course.chapters.length}"
      puts "Output: #{output_dir}"
      puts "Parallel: #{parallel_count}"
      puts "=" * 50

      results = course.chapters.each_with_index.map do |chapter_info, i|
        puts "\n[Chapter #{i + 1}/#{course.chapters.length}] #{chapter_info.title}"
        puts "-" * 50
        download_chapter(client, course_id, chapter_info.id, output_dir, parallel_count)
      end

      puts "\nAll chapters completed!"
      results
    end

    # Returns a ChapterDownloadResult listing what was skipped or failed.
    def download_chapter(client, course_id, chapter_id, output_dir, parallel_count)
      chapter = client.fetch_chapter(course_id, chapter_id)
      download_fetched_chapter(client, chapter, output_dir, parallel_count)
    end

    # The parts default to the download command's flags; sync passes its own.
    def download_fetched_chapter(client, chapter, output_dir, parallel_count,
                                 references: options[:references],
                                 references_only: options[:references_only],
                                 exercises: options[:exercises],
                                 trim_lessons: options.fetch(:trim_lessons, true))
      result = ChapterDownloadResult.new(chapter_id: chapter.id, chapter_title: chapter.title)

      chapter_dir = OutputLayout.chapter_dir(output_dir, chapter.course_title, chapter.number, chapter.title)
      FileUtils.mkdir_p(chapter_dir)

      puts "Chapter: #{chapter.title}"
      puts "Output: #{chapter_dir}"

      unless references_only
        download_videos(client, chapter, chapter_dir, parallel_count, result, trim_lessons: trim_lessons)
      end

      if references || references_only
        download_references(client, chapter.course_id, chapter.id, chapter, chapter_dir, result)
      end

      download_exercises(client, chapter, chapter_dir, result) if exercises
      result
    end

    def download_videos(client, chapter, chapter_dir, parallel_count, result, trim_lessons: true)
      course_id = chapter.course_id
      chapter_id = chapter.id

      # Prepare download tasks
      tasks = []
      sections = chapter.video_sections
      sections.each_with_index do |section, i|
        label = "[#{i + 1}/#{sections.length}] #{section.title}"
        begin
          video_info = fetch_video_info(client, course_id, chapter_id, section)
        rescue SectionLockedError
          puts "#{label} - #{LOCKED_SKIP_MESSAGE}"
          result.add_issue(:locked, section.title)
          next
        end

        unless video_info.hls_url
          skip_video_without_hls(section, video_info, label, result)
          next
        end

        filename = OutputLayout.video_filename(i + 1, section.title)
        output_path = File.join(chapter_dir, filename)

        if File.exist?(output_path)
          puts "#{label} - Already exists, skipping..."
          next
        end

        tasks << {
          index: i + 1,
          total: sections.length,
          title: section.title,
          hls_url: video_info.hls_url,
          output_path: output_path,
          filename: filename,
          duration: video_info.length || 0,
          trim: (lesson_trim(video_info) if section.lesson? && trim_lessons)
        }
      end

      if tasks.empty?
        puts "No videos to download."
      else
        puts "Downloading #{tasks.length} videos..."
        download_parallel(tasks, parallel_count).each do |err|
          result.add_issue(:video_failed, err[:task][:title], err[:error].message)
        end
        puts "Downloads completed!"
      end
    end

    # Both MovieInfo and Lesson answer hls_url and length. Each fetch is
    # memoized by the client, so the reference phase reuses it.
    def fetch_video_info(client, course_id, chapter_id, section)
      if section.lesson?
        client.fetch_lesson(course_id, chapter_id, section.id)
      else
        client.fetch_movie_info(course_id, chapter_id, section.id)
      end
    end

    # The lead-in ends where the official player starts; the break and the
    # trailing silence are not in the API (lectures overrun), so they are
    # detected in the audio.
    def lesson_trim(lesson)
      HlsDownloader::Trim.new(head_seconds: lesson.start_offset, quiet_stretches: true)
    end

    def skip_video_without_hls(section, video_info, label, result)
      if section.lesson?
        status = "broadcast_status: #{video_info.broadcast_status}"
        puts "#{label} - Archive video not available yet (#{status}), skipping; " \
             "a later run will download it once the archive is published..."
        result.add_issue(:no_archive, section.title, status)
      else
        puts "#{label} - No HLS URL, skipping..."
        result.add_issue(:no_hls_url, section.title)
      end
    end

    def download_references(client, course_id, chapter_id, chapter, chapter_dir, result)
      sections = chapter.reference_sections

      if sections.empty?
        puts "No reference materials found."
        return
      end

      puts "Downloading reference materials..."
      dedup = ReferenceDedup.new([], [], false)
      sections.each_with_index do |section, i|
        label = "[#{i + 1}/#{sections.length}] #{section.title}"
        begin
          references = client.fetch_section_references(course_id, chapter_id, section)
        rescue SectionLockedError
          puts "#{label} - #{LOCKED_SKIP_MESSAGE}"
          result.add_issue(:locked, section.title)
          next
        end

        if references.empty?
          puts "#{label} - No references, skipping..."
          next
        end

        references.each_with_index do |reference, j|
          download_reference(reference, section, i + 1, j, references.length, chapter_dir, label, client, dedup, result)
        end
      end
    end

    # Deduplication state of one chapter's references. seen: signatures of
    # the PDFs saved or found so far. pending: references whose PDF already
    # exists but whose signature is not known yet. unchecked: a pending
    # signature could not be computed.
    ReferenceDedup = Struct.new(:seen, :pending, :unchecked)
    PendingReference = Struct.new(:reference, :section, :filename, :label)

    def download_reference(reference, section, index, ref_index, ref_count, chapter_dir, label, client, dedup, result)
      filename = OutputLayout.reference_filename(index, section.title, ref_index, ref_count)
      output_path = File.join(chapter_dir, filename)

      if File.exist?(output_path)
        puts "#{label} - #{filename} already exists, skipping..."
        # Its signature only matters if a later reference has to be rendered,
        # so a chapter whose PDFs all exist costs no page loads.
        dedup.pending << PendingReference.new(reference, section, filename, label)
        return
      end

      check_existing_references(client, dedup, result)
      if dedup.unchecked
        # Rendering without knowing what the kept PDFs contain could save a
        # duplicate; leave it to a later run (the issue keeps sync from
        # marking the chapter complete).
        puts "#{label} - not saved: an existing PDF of this chapter could not be checked, a later run will retry..."
        result.add_issue(:reference_failed, section.title, "skipped: an existing reference PDF could not be checked")
        return
      end

      outcome, signature = client.render_reference_to_pdf(reference, output_path, skip_signatures: dedup.seen)
      if outcome == :duplicate
        puts "#{label} - same material as an earlier section, skipping..."
        return
      end

      dedup.seen << signature
      puts "#{label} - saved #{filename} (#{outcome})"
    rescue StandardError => e
      puts "#{label} - failed: #{e.message}"
      result.add_issue(:reference_failed, section.title, e.message)
    end

    # Learns the signatures of PDFs saved by an earlier run, so a reference
    # that was skipped as a duplicate then is recognised again now.
    def check_existing_references(client, dedup, result)
      return if dedup.pending.empty?

      puts "Checking #{dedup.pending.length} existing reference PDF(s) so the same material is not saved twice " \
           "(opens each page, a few seconds each)..."
      dedup.pending.each do |pending|
        signature = client.reference_signature(pending.reference)
        dedup.seen << signature unless dedup.seen.include?(signature)
      rescue StandardError => e
        puts "#{pending.label} - could not check #{pending.filename}: #{e.message}"
        result.add_issue(:reference_failed, pending.section.title, "checking the existing PDF failed: #{e.message}")
        dedup.unchecked = true
      end
      dedup.pending.clear
    end

    def download_exercises(client, chapter, chapter_dir, result)
      sections = chapter.exercise_sections
      if sections.empty?
        puts "No confirmation exercises found."
        return
      end

      puts "Saving confirmation exercises as JSON..."
      sections.each_with_index do |section, i|
        label = "[#{i + 1}/#{sections.length}] #{section.title}"
        filename = OutputLayout.exercise_filename(i + 1, section.title, section.resource_type)
        output_path = File.join(chapter_dir, filename)

        if File.exist?(output_path)
          puts "#{label} - #{filename} already exists, skipping..."
          next
        end

        # The page of a closed section only shows a permission message, and
        # it stays closed, so retrying would fail the chapter forever.
        if section.content_unavailable?
          puts "#{label} - No longer served by ZEN (content_available: false), skipping..."
          next
        end

        begin
          exercise = client.fetch_exercise(section)
          if exercise.empty?
            puts "#{label} - No content yet (locked or not attempted), skipping..."
            result.add_issue(:exercise_no_content, section.title)
            next
          end

          File.write(output_path, JSON.pretty_generate(exercise.to_h))
          puts "#{label} - saved #{filename}"
        rescue StandardError => e
          puts "#{label} - failed: #{e.message}"
          result.add_issue(:exercise_failed, section.title, e.message)
        end
      end
    end

    LOCKED_SKIP_MESSAGE = "Not unlocked yet, skipping (finish the earlier sections first)..."

    # Returns the failed downloads as [{ task:, error: }].
    def download_parallel(tasks, parallel_count)
      multi = TTY::ProgressBar::Multi.new("[:bar] :current/:total", width: 40, output: $stdout)

      # Find the longest title for alignment (using display width for CJK characters)
      max_display_width = tasks.map { |t| Unicode::DisplayWidth.of(truncate_title(t[:title], 25)) }.max

      # Create progress bars for each task (sorted by index)
      bars = {}
      tasks.sort_by { |t| t[:index] }.each do |task|
        label = pad_to_width(truncate_title(task[:title], 25), max_display_width)
        total = task[:duration] > 0 ? task[:duration] : 100
        bar = multi.register("[#{task[:index]}/#{task[:total]}] #{label} [:bar] :percent",
                             total: total,
                             width: 15,
                             complete: "█",
                             incomplete: "░",
                             output: $stdout)
        bar.start  # Start all bars upfront to fix display order
        bars[task[:index]] = { bar: bar, task: task }
      end

      queue = Queue.new
      tasks.each { |task| queue << task }

      # Shared by all videos so the segment connections are capped per process.
      segment_pool = SegmentPool.new

      errors = []
      trimmed = []
      mutex = Mutex.new

      threads = parallel_count.times.map do
        Thread.new do
          while (task = queue.pop(true) rescue nil)
            bar_info = bars[task[:index]]
            bar = bar_info[:bar]

            begin
              trim_result = download_with_progress(task[:hls_url], task[:output_path], task[:duration],
                                                   segment_pool: segment_pool, trim: task[:trim]) do |fraction|
                bar.current = (fraction * bar.total).floor
              end
              mutex.synchronize { trimmed << [task, trim_result] } if trim_result
              bar.current = bar.total
              bar.finish
            rescue StandardError => e
              mutex.synchronize do
                errors << { task: task, error: e }
              end
              bar.finish
            end
          end
        end
      end

      threads.each(&:join)
      segment_pool.shutdown

      puts ""
      # Printed after the bars, since a line printed while they redraw garbles them.
      print_trimmed(trimmed)
      unless errors.empty?
        puts "Failed downloads:"
        errors.each do |err|
          puts "  - #{err[:task][:filename]}: #{err[:error].message}"
        end
      end
      errors
    end

    def print_trimmed(trimmed)
      return if trimmed.empty?

      puts "Trimmed lesson silence:"
      trimmed.sort_by { |task, _| task[:index] }.each do |task, trim_result|
        puts "  - #{task[:filename]}: #{trim_result.summary}"
      end
    end

    def truncate_title(title, max_length)
      return title if title.length <= max_length

      title[0, max_length - 3] + "..."
    end

    def pad_to_width(str, target_width)
      current_width = Unicode::DisplayWidth.of(str)
      padding = target_width - current_width
      padding > 0 ? str + (" " * padding) : str
    end

    # Yields the fraction of the video done (0.0..1.0). Returns the
    # HlsDownloader::TrimResult when trim was given and applied, else nil.
    def download_with_progress(hls_url, output_path, duration, segment_pool:, trim: nil, &on_progress)
      HlsDownloader.new(pool: segment_pool).download(hls_url, output_path, trim: trim, &on_progress)
    rescue HlsDownloader::UnsupportedPlaylist => e
      slower = trim ? "slower, silence not trimmed" : "slower"
      puts "#{File.basename(output_path)}: #{e.message}; falling back to a direct ffmpeg download (#{slower})"
      download_with_ffmpeg(hls_url, output_path, duration, &on_progress)
      nil
    end

    # Lets ffmpeg fetch the HLS URL itself, one segment at a time. Kept for
    # playlists HlsDownloader does not implement.
    def download_with_ffmpeg(hls_url, output_path, duration)
      temp_path = "/tmp/zen_download_#{Process.pid}_#{Thread.current.object_id}_#{Time.now.to_i}.mp4"
      progress_path = "/tmp/zen_progress_#{Process.pid}_#{Thread.current.object_id}_#{Time.now.to_i}.txt"

      cmd = [
        "ffmpeg",
        "-i", hls_url,
        "-c", "copy",
        "-bsf:a", "aac_adtstoasc",
        "-y",
        "-loglevel", "error",
        "-progress", progress_path,
        temp_path
      ]

      pid = spawn(*cmd, out: File::NULL, err: File::NULL)
      done = false

      # Monitor progress in background
      monitor_thread = Thread.new do
        last_time = 0
        until done
          if File.exist?(progress_path)
            content = File.read(progress_path) rescue ""
            # Find the last valid out_time_ms value (not N/A)
            matches = content.scan(/out_time_ms=(\d+)/)
            if matches.any?
              current_us = matches.last[0].to_i
              current_sec = current_us / 1_000_000
              if duration > 0 && current_sec != last_time
                yield [current_sec, duration].min.fdiv(duration)
                last_time = current_sec
              end
            end
          end
          sleep 0.2
        end
      end

      _, status = Process.wait2(pid)
      done = true
      monitor_thread.join

      FileUtils.rm_f(progress_path)

      unless status.success?
        raise Error, "ffmpeg failed (exit code: #{status.exitstatus})"
      end

      FileUtils.mv(temp_path, output_path)
    rescue StandardError => e
      done = true
      FileUtils.rm_f(temp_path)
      FileUtils.rm_f(progress_path)
      raise e
    end

    def download_hls(hls_url, output_path)
      # Use a temp file with ASCII name to avoid ffmpeg issues with Japanese filenames
      temp_path = "/tmp/zen_download_#{Process.pid}_#{Time.now.to_i}.mp4"

      cmd = [
        "ffmpeg",
        "-i", hls_url,
        "-c", "copy",
        "-bsf:a", "aac_adtstoasc",
        "-y",
        "-loglevel", "error",
        "-stats",
        temp_path
      ]

      result = system(*cmd)

      unless result
        raise Error, "ffmpeg failed to download video (exit code: #{$?.exitstatus})"
      end

      FileUtils.mv(temp_path, output_path)
    rescue StandardError => e
      FileUtils.rm_f(temp_path)
      raise e
    end
  end
end
