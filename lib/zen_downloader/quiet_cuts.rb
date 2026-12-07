# frozen_string_literal: true

module ZenDownloader
  # Pure: decides what to cut from a lesson recording, given the RMS level
  # of each second of its audio. Breaks (a "review time" with quiet music)
  # and the dead air after the lecture are both long runs of quiet seconds;
  # measured on real lessons, speech is around -21 dB and the break music
  # -37..-41 dB.
  module QuietCuts
    # Any threshold from -26 to -30 dB found the same stretches.
    QUIET_THRESHOLD_DB = -28
    # Shorter quiet runs in the middle are pauses in the lecture (seen up to
    # 46 s); breaks measured 273-326 s.
    MIN_BREAK = 60
    # Shorter quiet ends are kept: a pause, not the dead air after the lecture.
    MIN_TRAILING_SILENCE = 10
    # Kept at each edge of a cut so that no word is clipped.
    MARGIN = 2

    # Seconds from the start of the audio; end is exclusive.
    Run = Struct.new(:start, :end)
    # Intervals to cut, in seconds from the start of the audio. tail runs to
    # infinity, since the audio can end a little before the playlist does.
    Plan = Struct.new(:breaks, :tail) do
      def intervals
        breaks + [tail].compact
      end
    end

    module_function

    def quiet_runs(levels)
      runs = []
      levels.each_with_index do |level, second|
        next unless level < QUIET_THRESHOLD_DB

        if runs.last&.end == second
          runs.last.end = second + 1
        else
          runs << Run.new(second, second + 1)
        end
      end
      runs
    end

    def plan(levels)
      runs = quiet_runs(levels)
      tail_run = runs.last if runs.last&.end == levels.size
      tail = (tail_run.start + MARGIN..Float::INFINITY) if tail_run && length(tail_run) >= MIN_TRAILING_SILENCE
      breaks = (runs - [tail_run]).select { |run| length(run) >= MIN_BREAK }
                                  .map { |run| (run.start + MARGIN)..(run.end - MARGIN) }
      Plan.new(breaks, tail)
    end

    def length(run)
      run.end - run.start
    end
  end
end
