# frozen_string_literal: true

RSpec.describe OpenLanes::Config do
  include SettingsIn

  def parse(text) = described_class.parse(text, path: "/p/.openlanes/config.yml")

  it "reads default_branch, the branch plans are created on" do
    expect(parse("default_branch: kig/trunk\n").default_branch).to eq("kig/trunk")
  end

  it "writes it back" do
    expect(settings_in(described_class.new(default_branch: "master").to_yaml)).to eq(settings_in("default_branch: master\n"))
  end

  it "refuses a value that is not one word, naming the file" do
    expect { parse("default_branch: my branch\n") }
      .to raise_error(OpenLanes::Error, %r{/p/\.openlanes/config\.yml: default_branch: "my branch" is not a branch name})
  end

  it "refuses a value that is not text" do
    expect { parse("default_branch: 3\n") }.to raise_error(OpenLanes::Error, /default_branch: 3 is not a branch name/)
  end

  it "has none by default, which leaves git to say" do
    expect(parse("jobs: 2\n").default_branch).to be_nil
  end
end
