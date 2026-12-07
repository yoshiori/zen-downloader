# frozen_string_literal: true

require "fileutils"
require "json"
require "time"

module ZenDownloader
  # Downloads every chapter the user has finished (progress "passed") that is
  # not yet marked complete, verifies the files and marks the verified ones,
  # so an unattended run only ever touches new work.
  class Sync
    # Contract with the video pipeline: it only picks up chapter directories
    # that contain this file. Do not rename or move it.
    MARKER_FILENAME = ".zen-complete.json"
    MARKER_SCHEMA_VERSION = 1

    Failure = Struct.new(:label, :reason)

    class Report
      attr_reader :completed, :failed, :would_download
      attr_accessor :already_complete, :not_passed

      def initialize
        @completed = []
        @failed = []
        @would_download = []
        @already_complete = 0
        @not_passed = 0
      end

      def success?
        @failed.empty?
      end
    end

    # download: called with a fetched Chapter; downloads every part of it and
    # returns its ChapterDownloadResult.
    def initialize(client:, output_dir:, download:, out: $stdout, clock: -> { Time.now })
      @client = client
      @output_dir = output_dir
      @download = download
      @out = out
      @clock = clock
    end

    # Errors listing the courses propagate: nothing has been done yet, and the
    # cause (config, login, network) needs the user. Anything after that is
    # recorded per course or chapter so one failure cannot block the rest.
    def run(dry_run: false)
      report = Report.new
      @client.fetch_my_courses.each do |enrolled|
        sync_course(enrolled, report, dry_run)
      end
      print_summary(report, dry_run)
      report
    end

    private

    def sync_course(enrolled, report, dry_run)
      course = @client.fetch_course(enrolled.id)
      @out.puts "Course: #{OutputLayout.sanitize_filename(course.title)}" if dry_run

      course.chapters.each do |info|
        unless info.progress.passed?
          report.not_passed += 1
          next
        end

        dir = OutputLayout.chapter_dir(@output_dir, course.title, info.title)
        if File.exist?(File.join(dir, MARKER_FILENAME))
          report.already_complete += 1
        elsif dry_run
          report.would_download << dir
          @out.puts "  would download: #{File.basename(dir)}"
        else
          sync_chapter(course, info, dir, report)
        end
      end
    rescue StandardError => e
      report.failed << Failure.new(OutputLayout.sanitize_filename(enrolled.title), error_reason(e))
    end

    def sync_chapter(course, info, dir, report)
      label = label_for(dir)
      @out.puts "\n[Sync] #{label}"

      chapter = @client.fetch_chapter(course.id, info.id)
      fetched_dir = OutputLayout.chapter_dir(@output_dir, chapter.course_title, chapter.title)
      unless fetched_dir == dir
        raise Error, "Chapter directory mismatch: the course lists #{dir} but the chapter API gives #{fetched_dir}. " \
                     "Rename the directory or update the sync to follow the new title."
      end

      result = @download.call(chapter)
      problems = verification_problems(chapter, result, dir)
      if problems.empty?
        write_marker(course, chapter, dir)
        report.completed << label
      else
        report.failed << Failure.new(label, problems.join(", "))
      end
    rescue StandardError => e
      @out.puts "Sync failed for #{label}: #{e.class}: #{e.message}"
      report.failed << Failure.new(label, error_reason(e))
    end

    # Returns the problem kinds (issue kinds, missing_file, empty_file).
    # Reference PDFs are only checked through the issues: identical materials
    # are saved once, so how many files to expect is not known up front.
    def verification_problems(chapter, result, dir)
      problems = result.issues.map(&:kind)
      expected_files(chapter).each do |filename|
        path = File.join(dir, filename)
        if !File.exist?(path)
          @out.puts "Verification: #{filename} is missing"
          problems << :missing_file
        elsif File.zero?(path)
          @out.puts "Verification: #{filename} is empty"
          problems << :empty_file
        end
      end
      problems.uniq
    end

    def expected_files(chapter)
      videos = chapter.video_sections.each_with_index.map { |s, i| OutputLayout.video_filename(i + 1, s.title) }
      exercises = chapter.exercise_sections.each_with_index.map { |s, i| OutputLayout.exercise_filename(i + 1, s.title) }
      videos + exercises
    end

    # Written via rename so a reader never sees a half-written marker.
    def write_marker(course, chapter, dir)
      marker = {
        schema_version: MARKER_SCHEMA_VERSION,
        course_id: course.id,
        chapter_id: chapter.id,
        course_title: chapter.course_title,
        chapter_title: chapter.title,
        completed_at: @clock.call.iso8601,
        video_count: chapter.video_sections.length,
        exercise_count: chapter.exercise_sections.length
      }
      path = File.join(dir, MARKER_FILENAME)
      temp_path = "#{path}.tmp-#{Process.pid}"
      File.write(temp_path, JSON.pretty_generate(marker) + "\n")
      File.rename(temp_path, path)
    ensure
      FileUtils.rm_f(temp_path) if temp_path
    end

    def label_for(dir)
      "#{File.basename(File.dirname(dir))}/#{File.basename(dir)}"
    end

    def error_reason(error)
      "#{error.class}: #{error.message}"
    end

    def print_summary(report, dry_run)
      @out.puts
      @out.puts "Sync summary"
      report.completed.each { |label| @out.puts "  completed: #{label}" }
      report.failed.each { |failure| @out.puts "  failed: #{failure.label} (#{failure.reason})" }
      totals = "completed=#{report.completed.length} failed=#{report.failed.length} " \
               "already_complete=#{report.already_complete} not_passed=#{report.not_passed}"
      totals += " would_download=#{report.would_download.length}" if dry_run
      @out.puts "  totals: #{totals}"
    end
  end
end
