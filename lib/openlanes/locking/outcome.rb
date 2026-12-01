# frozen_string_literal: true

module OpenLanes
  module Locking
    # What one `acquire`, `release` or `bind` came to.
    #
    # @!attribute [r] status
    #   @return [Symbol] `:done`, `:refused` (somebody else holds it, or there
    #     was nothing to release), `:failed` (the register could not answer
    #     this time) or `:mismatch` (the checkout's locks live in another
    #     store than Redis, which asking again does not mend)
    # @!attribute [r] message
    #   @return [String] the register's first line, for the log
    # @!attribute [r] holder
    #   @return [String, nil] who stood in the way of a refused `acquire`,
    #     as {Lock#to_s} names them
    Outcome = Data.define(:status, :message, :holder) do
      def initialize(status:, message: "", holder: nil) = super

      # @return [Boolean]
      def done? = status == :done

      # @return [Boolean]
      def failed? = status == :failed

      # @return [Boolean]
      def mismatch? = status == :mismatch
    end
  end
end
