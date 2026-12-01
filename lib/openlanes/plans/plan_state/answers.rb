# frozen_string_literal: true

module OpenLanes
  module Plans
    class PlanState
      # A person's answers to an agent's `blocked.md` questions (M3), and who
      # asked them.
      class Answers < JournalSection
        # Appended to the agent's latest round, once: the check is made under
        # the lock the write takes, so two drains at once cannot both write it.
        #
        # @param agent [String]
        # @param entry [OpenLanes::Plans::Journal::Entry] the question with its answer
        # @return [OpenLanes::Plans::Journal::Entry, nil] nil when it was there
        # @raise [OpenLanes::Error] on an agent name that is not one token
        def answer!(agent, entry)
          journal_agent!(agent)

          written = nil
          record = entry.to_json_h
          update do |data|
            rounds = rounds_for(data, agent)
            written = entry unless rounds.each_value.any? { Array(it["entries"]).include?(record) }
            latest(rounds)["entries"] << record if written
          end
          written
        end

        # Whoever blocked last, by a round that settled Blocked or a Blocked
        # signature; neither kind outranks the other.
        #
        # @return [String, nil] nil when nothing on record ever blocked
        def blocked_by
          data = read
          blocks = blocked(data["stages"]) { it["finished_at"] || it["started_at"] } + blocked(data["signatures"]) { it["at"] }
          blocks.each_with_index.max_by { |(at, _), i| [at, i] }&.first&.last
        end

        # Where the time a drain last retired `blocked.md` is kept.
        UNBLOCKED = "unblocked_at"

        # A drain retired the plan's `blocked.md`: whatever block was open is
        # closed. Written by the drain because nothing else says so: it starts
        # no round, and the plan may sit idle long after ({#open_block}).
        #
        # @param at [Time]
        # @return [Time]
        def unblocked!(at)
          update { |data| data[UNBLOCKED] = at.utc.iso8601 }
          at
        end

        # The `Blocked` signature on the block that is open now: the latest
        # one, while nothing has closed it since. A round that started after
        # it, or a drain that retired `blocked.md` after it, says that block
        # was answered, so whatever blocks the plan now is a block nobody
        # signed: the arbitrator's cap ruling, or a `blocked.md` written by
        # hand. Read as the open block's, the old signature aged a plan
        # blocked today by weeks, and it was deferred or bombed on its first
        # tick (issue 300).
        #
        # @return [Hash, nil] the signature; nil when the open block is unsigned
        def open_block
          data = read
          signed = data["signatures"].rfind { it["status"] == "Blocked" } or return nil
          at = parse_time(signed["at"])
          closed = data["stages"].filter_map { it["started_at"] } + [data[UNBLOCKED]].compact
          signed unless closed.any? { parse_time(it) > at }
        end

        private

        # @return [Hash] the agent's latest journal round, the one that asked
        def latest(rounds) = rounds[(rounds.keys.map(&:to_i).max || 1).to_s] ||= { "entries" => [] }

        # @param records [Array<Hash>] stages or signatures
        # @yieldparam record [Hash]
        # @yieldreturn [String] when it blocked
        # @return [Array(Time, String)] each Blocked record's time and agent
        def blocked(records)
          records.select { it["status"] == "Blocked" }.map { [parse_time(yield(it)), it["agent"]] }
        end
      end
    end
  end
end
