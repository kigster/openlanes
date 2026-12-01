# frozen_string_literal: true

require "open3"
require "tmpdir"

# The gem ships the control room as web/dist, a build product nobody commits.
# These examples hold the build order in place: a gem built before the page
# would install a control room that serves a 404, and nothing else would say so.
RSpec.describe "packaging" do
  let(:root) { File.expand_path("../..", __dir__) }

  # Recipe name => [dependencies, body], read from the justfile's own layout:
  # a header at column 0 (`name params: deps`), its body indented beneath.
  def recipes
    current = nil
    File.readlines(File.join(root, "justfile"), chomp: true).each_with_object({}) do |line, found|
      if (header = line.match(/\A([a-z][\w-]*)[^:]*:(?!=)(.*)\z/))
        current = header[1]
        found[current] = [header[2].split.map { |dep| dep.delete_prefix("(").split("(").first }, +""]
      elsif line.match?(/\A\s+\S/) && current
        found[current][1] << line << "\n"
      elsif !line.strip.empty?
        current = nil
      end
    end
  end

  def depends_on?(table, name, target, seen = [])
    return true if name == target
    return false if seen.include?(name) || !table.key?(name)

    table[name][0].any? { |dep| depends_on?(table, dep, target, seen + [name]) }
  end

  it "keeps web/dist out of git" do
    expect(File.readlines(File.join(root, ".gitignore"), chomp: true)).to include("/web/dist")
  end

  it "builds the page before every justfile recipe that builds the gem" do
    table = recipes
    builders = table.select { |_, (_, body)| body.match?(/\bgem build\b/) }.keys

    expect(builders).not_to be_empty
    expect(builders).to all(satisfy { |name| depends_on?(table, name, "web-build") })
  end

  it "aborts gem build when web/dist/index.html is missing, naming just web-build" do
    Dir.mktmpdir do |dir|
      FileUtils.cp(File.join(root, "openlanes.gemspec"), dir)
      FileUtils.mkdir_p(File.join(dir, "lib", "openlanes"))
      FileUtils.cp(File.join(root, "lib", "openlanes", "version.rb"), File.join(dir, "lib", "openlanes"))
      script = '$0 = "gem"; ARGV.replace(["build"]); load "openlanes.gemspec"'

      _out, err, status = Open3.capture3(RbConfig.ruby, "-e", script, chdir: dir)

      expect(status).not_to be_success
      expect(err).to include("web/dist/index.html is missing").and include("just web-build")
    end
  end

  # Plan 035: `openlanes setup` bundles the shipped Brewfile; bin/ holds
  # contributor tools, which an installed gem cannot run. bin/ol-tee is the
  # one exception the gemspec names on purpose.
  describe "the gem's files" do
    let(:files) { Gem::Specification.load(File.join(root, "openlanes.gemspec")).files }

    # The directories code reads from disk once installed: each is named by a
    # `__dir__` or GEM_ROOT path somewhere in lib/.
    let(:runtime_dirs) { %w[lib agents schemas evals/cases skills exe libexec] }

    # Tracked under runtime_dirs and left out of the gem on purpose. The one
    # place such a file is named, each with the reason it is safe to leave.
    let(:unshipped) do
      {
        # The same schema as openlanes-config.schema.json, in YAML.
        # Config::Schema reads the JSON, and nothing in lib/ reads this one.
        "schemas/openlanes-config.schema.yaml" => "the YAML twin of the shipped .json schema"
      }
    end

    it "ships the Brewfile" do
      expect(files).to include("Brewfile")
    end

    it "ships the Slack app's manifest, which `slack connect` links to" do
      expect(files).to include("docs/slack-app-manifest.yml")
    end

    it "ships nothing from bin/ but ol-tee" do
      expect(files.grep(%r{\Abin/})).to eq(["bin/ol-tee"])
    end

    # Issue 299: the gemspec globbed lib/**/*.rb, so the CI scaffold's ERB
    # templates stayed behind and `ol init` crashed from an installed gem
    # while the suite, which runs the checkout, stayed green. The eval
    # fixtures' .openlanes.yml went the same way, past a glob that skips
    # dotfiles. Asked of every directory the runtime reads rather than of
    # those files, so the next data file put beside the code that reads it
    # fails here instead of in somebody's terminal.
    it "ships every file git tracks in the directories the runtime reads" do
      # `git ls-files` is the only list of what belongs here that no glob wrote, so this needs a checkout, not a `git archive` export.
      out, status = Open3.capture2("git", "ls-files", "-z", "--", *runtime_dirs, chdir: root)
      tracked = out.split("\0")

      expect([status.success?, tracked]).to match([true, include("lib/openlanes.rb")])
      expect(tracked - files - unshipped.keys).to be_empty
    end

    it "allows no file to stay out of the gem that is gone, or shipped after all" do
      expect(unshipped.keys.select { File.file?(File.join(root, it)) } - files).to eq(unshipped.keys)
    end

    # The checkout cannot answer whether the gem works: it holds every file,
    # shipped or not. This lays out only what the gemspec lists, as
    # `gem install` would, and runs that copy's own executable.
    context "when laid out as an install, holding only the files the gemspec lists" do
      let(:top) { File.realpath(Dir.mktmpdir("openlanes-packaging")) }
      let(:installed) { File.join(top, "gem") }
      let(:env) { { "ANTHROPIC_API_KEY" => nil, "OPENAI_API_KEY" => nil, "NO_COLOR" => "1" } }

      before do
        files.each do |file|
          target = File.join(installed, file)
          FileUtils.mkdir_p(File.dirname(target))
          # cp follows exe/ol and exe/lanes to the file they name, which is
          # what an install writes in their place.
          FileUtils.cp(File.join(root, file), target, preserve: true)
        end
      end

      after { FileUtils.rm_rf(top) }

      # @param provider [Symbol] what the project is for, which names its folder
      # @return [String] a Ruby project with nothing in it but a Gemfile
      def project(provider)
        File.join(top, "project-#{provider}").tap do |repo|
          FileUtils.mkdir_p(File.join(repo, ".git"))
          File.write(File.join(repo, "Gemfile"), "source 'https://rubygems.org'\n")
        end
      end

      it "scaffolds the CI file for every provider `init` offers" do
        OpenLanes::Setup::CiScaffold::PATHS.each do |provider, path|
          repo = project(provider)
          argv = %W[init --no-setup -y --ci #{provider} --merge-by auto --quality mvp]
          _out, err, status = Open3.capture3(env, File.join(installed, "exe", "openlanes"), *argv, chdir: repo, stdin_data: "")

          expect([provider, status.exitstatus, err]).to match([provider, 0, satisfy { !it.include?("Error") }])
          expect(File.read(File.join(repo, path))).to include("bundle exec rspec")
        end
      end

      # The recorded repo holds a .openlanes.yml, and the case holds every
      # file untouched: without the dotfile the passing recording scores FAIL.
      it "scores a recording whose repo holds a dotfile as the checkout does" do
        repo = project(:eval)
        out, err, status = Open3.capture3(env, File.join(installed, "exe", "openlanes"), "eval", "-c", "coverage-minimum", chdir: repo)

        expect([status.exitstatus, out + err]).to match([0, include("9/9").and(include("PASS"))])
      end
    end

    it "keeps bin/setup bundling the same Brewfile in a checkout" do
      script = File.read(File.join(root, "bin", "setup"))
      expect(script).to include('--file="${project_root}/Brewfile"')
    end

    it "lists in the Brewfile every tool the engine shells out to" do
      brews = File.read(File.join(root, "Brewfile")).scan(/^brew '([^']+)'/).flatten
      expect(brews).to include("git", "gh", "redis", "just", "imagemagick", "vips", "jq")
    end
  end

  describe "README.md" do
    let(:readme) { File.read(File.join(root, "README.md")) }

    it "names the binary, port and config file the code uses" do
      expect(readme).to include("openlanes run", "127.0.0.1:11000", ".openlanes.yml")
    end

    # `agentilda-ai-setup` is a real repository the README links, so a bare
    # `tilda` would match it; the retired binary is the whole word.
    it "names none of the retired ones" do
      expect(readme).not_to match(/\btilda\b|4747|agentilda:/)
    end
  end
end
