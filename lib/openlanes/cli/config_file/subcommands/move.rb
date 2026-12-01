# frozen_string_literal: true

module OpenLanes
  module CLI
    module ConfigFile
      # `openlanes config move` — the legacy config file into the
      # `.openlanes/` folder, by `git mv` where it is tracked, with the keys
      # an older openlanes wrote rewritten as this one spells them.
      #
      # It is what a refused file's error points at, so it is the one project
      # command that does not read the file through the schema first.
      class Move < Base
        unchecked_config!
        desc "Move the legacy config file to #{OpenLanes::Project::FILE}, with git mv so its history follows, " \
             "and rewrite the keys an older openlanes wrote"

        dry_run_option "Show the move and what would be rewritten, without making either"

        example [
          "      # move it, and rewrite a v3.1.0 `lane:` as `starts:`",
          "-n    # show what would move and what would be rewritten"
        ]

        # Said when the project is already on this release's file and spelling.
        NOTHING = "Nothing to move: no #{OpenLanes::Project::LEGACY_FILE} here, " \
                  "and no key an older openlanes wrote in #{OpenLanes::Project::FILE}".freeze

        # @param options [Hash]
        # @return [void]
        def call(**options)
          quiet?(options)
          outcome = OpenLanes::Setup::ConfigMove.new(root: Dir.pwd).call(dry_run: dry_run?(options))
          return UI.line(NOTHING) if outcome.empty?

          will = dry_run?(options)
          outcome.moves.each { |from, to| puts "#{will ? "would move" : "moved"} #{from} -> #{to}" }
          outcome.rewrites.each { puts "#{will ? "would rewrite" : "rewrote"} #{it} in #{outcome.path}" }
        rescue OpenLanes::Error => e
          refuse(e.message, 65)
        end
      end
    end
  end
end
