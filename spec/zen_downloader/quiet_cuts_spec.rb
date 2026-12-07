# frozen_string_literal: true

require "spec_helper"

RSpec.describe ZenDownloader::QuietCuts do
  let(:speech) { -21.0 }
  let(:music) { -39.0 }
  let(:silence) { -Float::INFINITY }

  def levels(*parts)
    parts.flat_map { |level, seconds| [level] * seconds }
  end

  describe ".quiet_runs" do
    it "finds the maximal runs of seconds below the threshold, with an exclusive end" do
      runs = described_class.quiet_runs(levels([speech, 3], [music, 2], [speech, 1], [silence, 4]))
      expect(runs.map(&:to_a)).to eq([[3, 5], [6, 10]])
    end

    it "counts digital silence and quiet music alike, but not a second exactly at the threshold" do
      runs = described_class.quiet_runs([silence, -28.1, -28.0, -27.9, music])
      expect(runs.map(&:to_a)).to eq([[0, 2], [4, 5]])
    end

    it "finds a run that starts at 0" do
      expect(described_class.quiet_runs(levels([music, 2], [speech, 1])).map(&:to_a)).to eq([[0, 2]])
    end

    it "finds nothing in no levels" do
      expect(described_class.quiet_runs([])).to eq([])
    end
  end

  describe ".plan" do
    it "cuts a break in the middle, keeping 2 s on each side" do
      plan = described_class.plan(levels([speech, 100], [music, 300], [speech, 100]))
      expect(plan.breaks).to eq([102..398])
      expect(plan.tail).to be_nil
    end

    it "keeps a quiet stretch in the middle shorter than 60 s (a pause in the lecture)" do
      plan = described_class.plan(levels([speech, 100], [music, 59], [speech, 100]))
      expect(plan.breaks).to eq([])
    end

    it "cuts a break of exactly 60 s" do
      expect(described_class.plan(levels([speech, 10], [music, 60], [speech, 10])).breaks).to eq([12..68])
    end

    it "cuts every break, including one that starts at 0" do
      plan = described_class.plan(levels([silence, 70], [speech, 10], [music, 80], [speech, 10]))
      expect(plan.breaks).to eq([2..68, 82..158])
    end

    it "cuts a quiet stretch that runs to the end from 2 s after it starts" do
      plan = described_class.plan(levels([speech, 100], [silence, 10]))
      expect(plan.tail).to eq(102..Float::INFINITY)
      expect(plan.breaks).to eq([])
    end

    it "keeps a quiet end shorter than 10 s" do
      expect(described_class.plan(levels([speech, 100], [silence, 9])).tail).to be_nil
    end

    it "treats a long quiet stretch at the end as the tail, not as a break" do
      plan = described_class.plan(levels([speech, 100], [music, 200]))
      expect(plan.tail).to eq(102..Float::INFINITY)
      expect(plan.breaks).to eq([])
    end

    it "cuts nothing in a recording without quiet stretches" do
      plan = described_class.plan(levels([speech, 500]))
      expect([plan.breaks, plan.tail]).to eq([[], nil])
    end

    it "lists the cut intervals, the tail last" do
      plan = described_class.plan(levels([speech, 10], [music, 60], [speech, 10], [silence, 20]))
      expect(plan.intervals).to eq([12..68, 82..Float::INFINITY])
    end
  end
end
