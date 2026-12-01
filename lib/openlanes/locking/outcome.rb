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
    # @!attribute [r] discarded
    #   @return [Array<String>] a line per lock a `bind` deleted from the
    #     store it left: the record's file, its scope and its holder
    Outcome = Data.define(:status, :message, :holder, :discarded) do
      def initialize(status:, message: "", holder: nil, discarded: []) = super

      # @return [Boolean]
      def done? = status == :done

      # @return [Boolean]
      def failed? = status == :failed

      # @return [Boolean]
      def mismatch? = status == :mismatch
    end
  end
end
