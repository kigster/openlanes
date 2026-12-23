# frozen_string_literal: true

module OpenLanes
  module Plans
    class PlanState
      # A `state.json` that is there and cannot be read, parsed, written, or
      # whose JSON is the wrong shape: conflict markers a rebase left, a hand
      # edit (`{"stages": null}`), a directory sitting at the path, a file
      # the process may not open or write.
      #
      # It names its plan folder, which a bare {OpenLanes::Error} did not: the
      # engine's loop could not tell which plan to step around, so one bad
      # file took every plan down with it (issue 305). Still an
      # {OpenLanes::Error}, so every caller that rescued that keeps working.
      class Unreadable < OpenLanes::Error
        # @param dir [String] the plan folder
        # @param why [String] what the read said, without the path
        def initialize(dir, why)
          @dir = dir
          @why = why
          super("#{File.join(dir, FILENAME)} #{why}")
        end

        # @return [String] the plan folder
        attr_reader :dir

        # @return [String] the file by its name and what is wrong with it,
        #   short enough for the idle line
        def reason = "#{FILENAME} #{@why}"
      end
    end
  end
end
