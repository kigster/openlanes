# frozen_string_literal: true

module OpenLanes
  module Engine
    class SetAside
      # Rounds that ended while a plan was unreadable: close them once the
      # file reads again, because {Dispatcher::Settle#shelve} cannot write
      # `handed_back` into a file it cannot parse.
      class Shelves
        def initialize
          @items = []
        end

        # @param ordinal [#to_s]
        # @param agent [String]
        # @param round [Integer]
        # @return [void]
        def remember(ordinal, agent, round)
          @items << { ordinal: ordinal.to_s, agent:, round: }
        end

        # @param ordinal [#to_s]
        # @return [Array<Hash>]
        def take(ordinal)
          taken, @items = @items.partition { it[:ordinal] == ordinal.to_s }
          taken
        end

        # @param present [Hash{String => true}] ordinals still in the tree
        # @return [void]
        def prune(present) = @items.select! { present.key?(it[:ordinal]) }

        # @return [Array<String>]
        def ordinals = @items.map { it[:ordinal] }
      end
    end
  end
end
