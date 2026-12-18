# frozen_string_literal: true

RSpec.describe Cosmo::Continuable::Step do
  let(:continuation) { Cosmo::Continuable::Continuation.new }

  describe "#advance!" do
    it "moves the cursor one past itself" do
      step = described_class.new("import", 4, resumed: false, continuation:)

      step.advance!

      expect(step.cursor).to eq(5)
    end

    it "moves the cursor one past from" do
      step = described_class.new("import", 4, resumed: false, continuation:)

      step.advance!(from: 41)

      expect([step.cursor, step.advanced?]).to eq([42, true])
    end

    it "raises when the cursor has no next value" do
      step = described_class.new("import", nil, resumed: false, continuation:)

      expect { step.advance! }.to raise_error(Cosmo::ArgumentError, "cursor nil of step import has no succ")
    end
  end
end
