# frozen_string_literal: true

module OpenLanes
  # First line of an exception, as UTF-8. Invalid bytes used to raise
  # `ArgumentError` from `lines` / `strip` and escape a rescue that meant
  # to contain the original error (issue 305, the review of PR 316).
  module Brief
    module_function

    # @param error [#message]
    # @return [String]
    def of(error)
      error.message.to_s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace).lines.first.to_s.strip
    end
  end
end
