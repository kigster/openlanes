# frozen_string_literal: true

%w[digest fileutils json time tmpdir].each { require it }

module OpenLanes
  module Plans
    class PlanState
      # The store under every {PlanState} section. A write locks, re-reads,
      # changes, and renames a temp file over the old one, so two agents
      # signing in one second cannot lose each other's line, and a reader never
      # sees half a file. The lock is in the temp dir, keyed by the plan's
      # number, because the folder it protects is renamed as the plan moves.
      class Document
        # Sections that must be arrays of objects when present: the readers
        # call `select` / `rfind` / `<<` on them, so a null or a number used
        # to take the engine down (issue 305, the review of PR 316).
        ARRAYS = %w[stages signatures messages extensions conversions rulings].freeze

        # Sections that must be objects when present. `null` is allowed: the
        # schema says so for some, and the readers treat a missing key as none.
        OBJECTS = %w[plan finished quality_ask global_lock merge_risk memory].freeze

        # @param text [String, nil]
        # @return [Time] the epoch for text that is not a time
        def self.parse_time(text)
          Time.iso8601(text.to_s)
        rescue ArgumentError
          Time.at(0)
        end

        # @param dir [String] a plan folder
        def initialize(dir:)
          @dir = dir
        end

        # @return [String]
        attr_reader :dir

        # @return [String]
        def path = File.join(dir, FILENAME)

        # @return [Boolean]
        def exist? = File.file?(path)

        # @return [Hash] the whole document, or a fresh one when there is none yet
        # @raise [Unreadable] when the file is there and cannot be opened, parsed,
        #   or does not have the shape the sections read
        def read
          raise Unreadable.new(dir, "cannot be read: it is a directory") if File.directory?(path)
          return skeleton unless exist?

          shaped(JSON.parse(File.read(path, encoding: "UTF-8")))
        rescue JSON::ParserError => e
          raise Unreadable.new(dir, "is not valid JSON: #{brief(e)}")
        rescue SystemCallError, IOError, EncodingError => e
          raise Unreadable.new(dir, "cannot be read: #{brief(e)}")
        end

        # The first write into a {Husk} is refused: that write is what turned a
        # folder holding only a `.DS_Store` into one that looked like a plan.
        # Refused with a warning rather than an error, because the callers that
        # reach it (a stage the curator pends, a round recovery records) run
        # inside a round, and a raise there takes the whole run down over a
        # folder that should simply be left alone. The block is not run.
        #
        # @yieldparam data [Hash] mutate in place, under the lock
        # @return [Hash] what was written, or what is there when the write was refused
        def update
          return refuse_husk if !exist? && Husk.husk?(dir)

          locked do
            data = read
            yield data
            data["plan"] = identity
            data["updated_at"] = Time.now.iso8601
            write(data)
            data
          end
        end

        # @return [Hash] the plan's number and slug, from its folder name right now
        def identity
          feature = Feature.parse(dir)
          feature ? { "ordinal" => feature.ordinal.to_s, "slug" => feature.slug } : { "ordinal" => nil, "slug" => File.basename(dir) }
        end

        private

        # @return [Hash]
        def skeleton
          { "$schema" => SCHEMA_ID, "version" => VERSION, "plan" => identity, "state" => nil,
            "updated_at" => nil, "stages" => [], "signatures" => [], "messages" => [] }
        end

        # @return [Hash] the skeleton, unwritten
        def refuse_husk
          UI.log("#{path} not written: #{File.basename(dir)} is a husk, not a plan",
            level: :warn,
            plan:  identity["ordinal"])
          read
        end

        # @param data [Hash]
        # @return [void]
        # @raise [Unreadable] when the file cannot be written: a directory
        #   sitting at the path, a folder the process may not write, a value
        #   JSON will not generate (invalid UTF-8 in a note)
        def write(data)
          tmp = "#{path}.#{Process.pid}.#{Thread.current.object_id}.tmp"
          File.write(tmp, "#{JSON.pretty_generate(data)}\n")
          File.rename(tmp, path)
        rescue JSON::GeneratorError, SystemCallError, IOError => e
          raise Unreadable.new(dir, "cannot be written: #{brief(e)}")
        ensure
          FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
        end

        # A parser or generator error's first line, as UTF-8: invalid bytes in
        # the file used to raise again from `strip` and escape the rescue.
        def brief(error)
          error.message.to_s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace).lines.first.to_s.strip
        end

        def shaped(data)
          raise Unreadable.new(dir, "is not a JSON object") unless data.is_a?(Hash)

          check_arrays(data)
          check_objects(data)
          skeleton.merge(data)
        end

        # @param data [Hash]
        # @return [void]
        # @raise [Unreadable] when a section's type is not what the readers expect
        def check_arrays(data)
          ARRAYS.each do |key|
            next unless data.key?(key)

            value = data[key]
            raise Unreadable.new(dir, "#{key} is not an array") unless value.is_a?(Array)
            raise Unreadable.new(dir, "#{key} items must be objects") unless value.all?(Hash)
          end
        end

        def check_objects(data)
          OBJECTS.each do |key|
            next unless data.key?(key)

            value = data[key]
            next if value.nil?

            raise Unreadable.new(dir, "#{key} is not an object") unless value.is_a?(Hash)
          end
        end

        # @return [Object] the block's value
        def locked
          lock = File.join(Dir.tmpdir, "openlanes-plan-#{lock_key}.lock")
          File.open(lock, File::RDWR | File::CREAT, 0o644) do |f|
            f.flock(File::LOCK_EX)
            yield
          end
        end

        # @return [String] the plans directory and the plan's number, stable while the folder is renamed
        def lock_key
          plans = File.expand_path(File.dirname(dir))
          Digest::SHA256.hexdigest("#{plans}\0#{identity["ordinal"] || File.basename(dir)}")[0, 16]
        end
      end
    end
  end
end
