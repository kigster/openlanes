# frozen_string_literal: true

# Real repositories in a temp dir: which branch is the default is read out of
# git's own refs and config, and a stub would only repeat what it was told.
# `init.defaultBranch` is set in each repository's own config wherever an
# example depends on it, because the machine's global value is not ours.
RSpec.describe OpenLanes::Vcs::DefaultBranch do
  let(:tmp) { File.realpath(Dir.mktmpdir("openlanes-default-branch")) }
  let(:repo) { File.join(tmp, "project") }

  after { FileUtils.rm_rf(tmp) }

  def git(*) = system("git", "-C", repo, "-c", "user.name=Example Dev", "-c", "user.email=dev@example.test", "-c", "commit.gpgsign=false", *, out: File::NULL, err: File::NULL)

  def init(branch)
    FileUtils.mkdir_p(repo)
    git("init", "-q", "--initial-branch=#{branch}")
    # A value no example's branch has, so the machine's own never decides.
    git("config", "init.defaultBranch", "unused")
  end

  def commit = git("commit", "-q", "--allow-empty", "-m", "initial")

  def origin_head(branch)
    git("update-ref", "refs/remotes/origin/#{branch}", "HEAD")
    git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/#{branch}")
  end

  def configure(text)
    path = OpenLanes::Project.config_path(repo)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  def resolved(path = repo) = described_class.resolve(path)

  it "is main outside a git repository" do
    expect(resolved(tmp)).to eq("main")
  end

  context "with one local branch and no origin" do
    before do
      init("master")
      commit
    end

    it "is that branch" do
      expect(resolved).to eq("master")
    end

    it "is still that branch from a subdirectory" do
      FileUtils.mkdir_p(File.join(repo, "lib"))

      expect(resolved(File.join(repo, "lib"))).to eq("master")
    end
  end

  it "is the branch HEAD names before the first commit" do
    init("master")

    expect(resolved).to eq("master")
  end

  context "with several local branches and no origin" do
    before do
      init("trunk")
      commit
      git("branch", "kig/side")
    end

    it "takes init.defaultBranch when a local branch has that name" do
      git("config", "init.defaultBranch", "trunk")

      expect(resolved).to eq("trunk")
    end

    it "ignores an init.defaultBranch no local branch has" do
      git("branch", "master")

      expect(resolved).to eq("master")
    end

    it "prefers main to master when both exist" do
      git("branch", "master")
      git("branch", "main")

      expect(resolved).to eq("main")
    end

    it "falls back to main when nothing tells the branches apart" do
      expect(resolved).to eq("main")
    end
  end

  context "with origin/HEAD recorded" do
    before do
      init("master")
      commit
      git("branch", "trunk")
      origin_head("trunk")
    end

    it "takes it over everything read from local branches" do
      git("config", "init.defaultBranch", "master")

      expect(resolved).to eq("trunk")
    end

    it "is the same from a linked worktree" do
      linked = File.join(tmp, "linked")
      git("worktree", "add", "-q", "-b", "kig/side", linked)

      expect(resolved(linked)).to eq("trunk")
    end
  end

  context "with default_branch: in .openlanes/config.yml" do
    before do
      init("master")
      commit
      origin_head("master")
    end

    it "takes it over origin/HEAD" do
      configure("default_branch: develop\n")

      expect(resolved).to eq("develop")
    end

    it "reads the primary checkout's file from a linked worktree, where it may not be committed" do
      configure("default_branch: develop\n")
      linked = File.join(tmp, "linked")
      git("worktree", "add", "-q", "-b", "kig/side", linked)

      expect(resolved(linked)).to eq("develop")
    end

    it "sees the file change" do
      configure("default_branch: develop\n")
      resolved
      configure("default_branch: release\n")
      File.utime(Time.now + 5, Time.now + 5, OpenLanes::Project.config_path(repo))

      expect(resolved).to eq("release")
    end

    it "derives the branch when the file names none" do
      configure("jobs: 2\n")

      expect(resolved).to eq("master")
    end

    it "derives the branch when the file cannot be used, rather than raise on the tick" do
      configure("no_such_key: 1\n")

      expect(resolved).to eq("master")
    end

    # A run asks on every tick: a broken file was parsed again each time.
    it "parses a file that cannot be used once, until it changes" do
      configure("no_such_key: 1\n")
      allow(OpenLanes::Config).to receive(:load).and_call_original
      3.times { resolved }

      expect(OpenLanes::Config).to have_received(:load).once
    end

    it "sees a broken file mended" do
      configure("no_such_key: 1\n")
      resolved
      configure("default_branch: release\n")
      File.utime(Time.now + 5, Time.now + 5, OpenLanes::Project.config_path(repo))

      expect(resolved).to eq("release")
    end
  end

  it "takes whatever names the configured branch, for a caller that has its own" do
    expect(described_class.resolve(tmp, configured: ->(_) { "trunk" })).to eq("trunk")
  end

  it "is reached through the Vcs facade" do
    init("master")

    expect(OpenLanes::Vcs.default_branch(repo)).to eq("master")
  end
end
