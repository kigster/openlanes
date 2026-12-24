# frozen_string_literal: true

RSpec.describe OpenLanes::Error do
  describe ".brief" do
    it "keeps the first line of a plain message" do
      expect(described_class.brief(StandardError.new("could not start\nand more"))).to eq("could not start")
    end

    it "scrubs invalid UTF-8 so lines and strip do not raise" do
      error = StandardError.new("could not start \xFF\nand more".b)

      expect { described_class.brief(error) }.not_to raise_error
      expect(described_class.brief(error)).to start_with("could not start")
    end
  end
end
