# frozen_string_literal: true

module OpenLanes
  module Live
    class Session
      # The board's publisher, including the plans this run has stepped around.
      module Board
        private

        def set_aside_entries = @aside&.entries || []

        def publisher_for(parts)
          Publisher.new(
            **parts,
            keys:         @keys,
            claims:       @claims,
            run_state:    @run_state,
            availability: @probes.method(:current),
            paused_clis:  method(:paused_clis),
            set_aside:    method(:set_aside_entries)
          )
        end
      end
    end
  end
end
