# frozen_string_literal: true

require "open3"

# Issue 296: every lock lives in Redis, so a run that cannot reach it ends
# at once, where it used to start and then refuse each plan. The real
# executable against an address nothing listens on, since the stubbed
# examples in cli/run_spec only cover the message a refusal was handed.
RSpec.describe "openlanes run without Redis", :tree do
  let(:exe) { File.expand_path("../../../exe/openlanes", __dir__) }
  let(:project) { File.dirname(plans_root) }

  # An agent CLI that fails loudly: nothing may get as far as starting one.
  let(:guard) do
    File.join(project, "nobin").tap do |dir|
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "claude"), "#!/bin/sh\necho \"claude must not run in this spec\" >&2\nexit 97\n")
      File.chmod(0o755, File.join(dir, "claude"))
    end
  end

  before { plans { |t| t.plan("001.00", :building, "tax-rule-dsl", files: { "spec.md" => spec_body, "plan.md" => "# Plan" }) } }

  it "exits 69 naming the Redis it could not reach, its password masked" do
    env = { "NO_COLOR" => "1", "PATH" => "#{guard}:#{ENV.fetch("PATH")}", "REDIS_URL" => "redis://engine:s3cret@127.0.0.1:1/0" }
    out, status = Open3.capture2e(env, exe, "run", "001", "--isolation", "shared", "--dir", plans_root, chdir: project)

    expect([status.exitstatus, strip_ansi(out)])
      .to match([69, %r{redis://engine:\*\*\*@127\.0\.0\.1:1/0.*openlanes run needs Redis}m])
    expect(out).not_to include("s3cret")
  end
end
