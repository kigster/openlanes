# frozen_string_literal: true

module OpenLanes
  module Locking
    # The register could not be read because the checkout's locks live in
    # another store than Redis: agent-lock's backend marker says `file`. An
    # {Unreadable} for a caller that only leaves plans alone, but asking
    # again does not mend it, so its message names the command that does.
    class Mismatch < Unreadable; end
  end
end
