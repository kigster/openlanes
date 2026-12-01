# frozen_string_literal: true

module OpenLanes
  module Locking
    # What stands between a checkout and its locks living in Redis, read
    # without changing anything.
    #
    # The mend is chosen from the cause, never cut out of an error's text:
    # every mismatch was once answered "run: alock switch-backend redis",
    # which does nothing for a marker that cannot be read.
    #
    # @!attribute [r] message
    #   @return [String] what is wrong, in one line
    # @!attribute [r] mend
    #   @return [String, nil] what puts it right when moving the checkout to
    #     Redis does not; nil when the move does, and the caller names the
    #     command that makes it (`openlanes setup`, or agent-lock's own)
    Fault = Data.define(:message, :mend) do
      def initialize(message:, mend: nil) = super
    end
  end
end
