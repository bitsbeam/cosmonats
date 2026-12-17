# frozen_string_literal: true

RSpec.describe Cosmo::Continuable::Continuation do
  describe "#step" do
    it "skips the steps an earlier run finished and resumes the one it stopped in from its cursor" do
      continuation = described_class.new({ completed: ["download"], current: ["import", 7] })
      steps = []

      continuation.step(:download, start: nil) { steps << :download }
      continuation.step(:import, start: 0) { |s| steps << [s.name, s.cursor, s.resumed?] }

      expect(steps).to eq([["import", 7, true]])
    end

    it "raises when the step is not the one an earlier run stopped in" do
      continuation = described_class.new({ current: ["import", 7] })

      expect { continuation.step(:download, start: nil) { nil } }
        .to raise_error(Cosmo::InvalidStepError, "step download found, expected to resume from step import")
    end

    it "raises when a step appears twice" do
      continuation = described_class.new
      continuation.step(:import, start: nil) { nil }

      expect { continuation.step(:import, start: nil) { nil } }.to raise_error(Cosmo::InvalidStepError, "step import appears twice")
    end

    it "raises when a step is nested in another" do
      continuation = described_class.new

      expect { continuation.step(:import, start: nil) { continuation.step(:notify, start: nil) { nil } } }
        .to raise_error(Cosmo::InvalidStepError, "step notify is nested in step import")
    end
  end

  describe "#checkpoint!" do
    context "when the worker is stopping" do
      it "unwinds to the continuation and marks it interrupted" do
        continuation = described_class.new(stopping: -> { true })

        catch(continuation) { continuation.checkpoint! }

        expect(continuation).to be_interrupted
      end
    end

    context "when the worker runs" do
      it "goes on" do
        continuation = described_class.new

        continuation.checkpoint!

        expect(continuation).not_to be_interrupted
      end
    end
  end

  describe "#state" do
    it "returns the finished steps, the step it stopped in with its cursor, and the counts" do
      continuation = described_class.new({ completed: ["download"], current: ["import", 7], failures: 2, resumptions: 3 })

      expect(continuation.state(resumptions: 4)).to eq(completed: ["download"], current: ["import", 7], failures: 2, resumptions: 4)
    end
  end
end
