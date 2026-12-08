require "test_helper"
require "open3"
require "tmpdir"
require "yaml"

class AiLiveWorkflowTest < ActiveSupport::TestCase
  HEAD = "1" * 40
  MOVED_HEAD = "2" * 40

  test "live tests run only through default branch dispatch and use the authorized SHA" do
    workflow = YAML.load_file(Rails.root.join(".github/workflows/ai-live.yml"))
    assert_equal [ "workflow_dispatch" ], workflow.fetch(true).keys

    authorize, live = workflow.fetch("jobs").values_at("authorize", "live")
    assert_equal "github.ref == format('refs/heads/{0}', github.event.repository.default_branch)", authorize.fetch("if")
    assert_equal "authorize", live.fetch("needs")
    assert_not_includes authorize.to_s, "secrets."

    checkout = live.fetch("steps").find { |step| step.fetch("name") == "Checkout code" }
    assert_equal "${{ needs.authorize.outputs.sha }}", checkout.fetch("with").fetch("ref")
    assert_equal false, checkout.fetch("with").fetch("persist-credentials")
  end

  test "an owner or administrator can authorize the current same-repository head" do
    expected = "sha=#{HEAD}\npull_request=42\n"

    assert_equal [ true, expected ], authorize
    assert_equal [ true, expected ], authorize("GITHUB_ACTOR_ID" => "43", "FIXTURE_PERMISSION" => "admin")
  end

  test "a stale or foreign pull request, an invalid input, and a writer are rejected" do
    [
      { "FIXTURE_HEAD" => MOVED_HEAD },
      { "FIXTURE_HEAD_REPO" => "2" },
      { "FIXTURE_BASE_REPO" => "2" },
      { "FIXTURE_BASE_REF" => "other" },
      { "FIXTURE_STATE" => "closed" },
      { "APPROVED_SHA" => "main" },
      { "REQUESTED_PR" => "not-a-number" },
      { "GITHUB_ACTOR_ID" => "43", "FIXTURE_PERMISSION" => "write" },
      { "FIXTURE_API_ERROR" => "1" }
    ].each do |overrides|
      assert_equal [ false, "" ], authorize(overrides), overrides.inspect
    end
  end

  private
    def authorize(overrides = {})
      workflow = YAML.load_file(Rails.root.join(".github/workflows/ai-live.yml"))
      script = workflow.fetch("jobs").fetch("authorize").fetch("steps").sole.fetch("run")

      Dir.mktmpdir do |directory|
        gh = File.join(directory, "gh")
        output = File.join(directory, "output")
        File.write(gh, <<~'BASH')
          #!/bin/bash
          [[ "$FIXTURE_API_ERROR" != 1 ]] || exit 1
          case "$1 $2" in
            'api repos/test/sure/collaborators/test-operator/permission')
              printf '%s\n' "$FIXTURE_PERMISSION" ;;
            'api repos/test/sure/pulls/42')
              printf '%s\t%s\t%s\t%s\t%s\n' "$FIXTURE_STATE" "$FIXTURE_HEAD" \
                "$FIXTURE_HEAD_REPO" "$FIXTURE_BASE_REF" "$FIXTURE_BASE_REPO" ;;
            *) exit 1 ;;
          esac
        BASH
        File.chmod(0o700, gh)
        File.write(output, "")

        env = {
          "PATH" => directory,
          "GITHUB_OUTPUT" => output,
          "GITHUB_ACTOR" => "test-operator",
          "GITHUB_ACTOR_ID" => "42",
          "GITHUB_REPOSITORY" => "test/sure",
          "GITHUB_REPOSITORY_ID" => "1",
          "OWNER_ID" => "42",
          "DEFAULT_BRANCH" => "main",
          "REQUESTED_PR" => "42",
          "APPROVED_SHA" => HEAD,
          "FIXTURE_STATE" => "open",
          "FIXTURE_HEAD" => HEAD,
          "FIXTURE_HEAD_REPO" => "1",
          "FIXTURE_BASE_REF" => "main",
          "FIXTURE_BASE_REPO" => "1"
        }
        _, _, status = Open3.capture3(env.merge(overrides), "/bin/bash", "-c", script, unsetenv_others: true)
        [ status.success?, File.read(output) ]
      end
    end
end
