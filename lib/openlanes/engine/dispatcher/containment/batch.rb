# frozen_string_literal: true

module OpenLanes
  module Engine
    class Dispatcher
      class Containment
        # Faults collected during one dispatch pass, so the same error on
        # several plans is one engine-wide trip, not each plan's cap.
        class Batch
          def initialize
            @pass = []
            @open = false
          end

          # @return [void]
          def start
            @open = true
            @pass = []
          end

          # @return [Boolean]
          def open? = @open

          # @param hit [Hash]
          # @return [void]
          def add(hit) = @pass << hit

          # @return [Hash{Array => Array<Hash>}]
          def groups
            @open = false
            grouped = @pass.group_by { Breaker.key(it[:error]) }
            @pass = []
            grouped
          end
        end
      end
    end
  end
end
