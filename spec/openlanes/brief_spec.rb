# frozen_string_literal: true

RSpec.describe OpenLanes::Brief do
  describe ".of" do
    it "keeps the first line of a plain message" do
      expect(described_class.of(StandardError.new("could not start\nand more"))).to eq("could not start")
    end

    it "scrubs invalid UTF-8 so lines and strip do not raise" do
      error = StandardError.new("could not start \xFF\nand more".b)

      expect { described_class.of(error) }.not_to raise_error
      expect(described_class.of(error)).to start_with("could not start")
    end
  end
end
