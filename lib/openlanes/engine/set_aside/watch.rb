# frozen_string_literal: true

module OpenLanes
  module Engine
    class SetAside
      # Whether a folder's `state.json` can be read, keyed by the plan's
      # number so a rename does not look like a repair.
      class Watch
        # The file is parsed only when it changed since the last look, and a
        # folder that is gone (a copy of the plan from before a rename) is
        # not looked at: read as "no file, so nothing wrong", it would put a
        # plan whose real folder is unreadable back in play for a tick.
        #
        # @param unreadable [Hash]
        # @param ordinal [String]
        # @param dir [String]
        # @return [Entry, Symbol, nil] what changed: the new entry, `:repaired`, or nothing
        def self.look(unreadable, ordinal, dir)
          return nil unless File.directory?(dir)

          print = fingerprint(dir)
          seen = unreadable[ordinal]
          return nil if seen && seen[:print] == print

          entry = verdict(ordinal, dir)
          unreadable[ordinal] = { print:, entry: }
          entry || (:repaired if seen && seen[:entry])
        end

        # @return [Entry, nil] nil for a file that reads
        def self.verdict(ordinal, dir)
          Plans::PlanState.for(dir).read
          nil
        rescue Plans::PlanState::Unreadable => e
          Entry.new(ordinal:, reason: e.reason, remedy: REPAIR, retry_at: nil)
        end

        # What changes whenever the file does: {Plans::PlanState::Document}
        # renames a new file over the old one, an editor or `git checkout`
        # moves its time or its size, and `chmod` changes mode (and ctime)
        # without touching inode, size or mtime. Missing mode, a later
        # `chmod 000` looked like the cached readable verdict, and
        # {Containment#step} re-raised {Plans::PlanState::Unreadable}.
        #
        # @return [Array, nil] nil when there is no file to stat
        def self.fingerprint(dir)
          stat = File.stat(File.join(dir, Plans::PlanState::FILENAME))
          [stat.ino, stat.size, stat.mtime.to_r, stat.mode]
        rescue SystemCallError
          nil
        end
      end
    end
  end
end
