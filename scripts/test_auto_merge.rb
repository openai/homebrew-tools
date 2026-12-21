# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "tmpdir"
require "yaml"

class AutoMergeTest < Minitest::Test
  WORKFLOW = YAML.load_file(File.expand_path("../.github/workflows/auto-merge-goreleaser.yml", __dir__))
  VERIFY = WORKFLOW.fetch("jobs").fetch("verify").fetch("steps").find { |step| step["id"] == "verify" }.fetch("run")

  def setup
    @pr = {
      author: { login: "app/openai-homebrew-releaser" },
      baseRefName: "main", body: "Automated with [GoReleaser]",
      files: [{ path: "Casks/openai.rb", changeType: "MODIFIED" }],
      headRefName: "openai-update", headRefOid: "a" * 40,
      headRepositoryOwner: { login: "openai" },
      isCrossRepository: false, isDraft: false, state: "OPEN",
      statusCheckRollup: [{ __typename: "CheckRun", workflowName: "Validate cask",
                           name: "validate-cask", status: "COMPLETED", conclusion: "SUCCESS" }],
    }
  end

  def test_concurrency_is_scoped_to_the_head_repository_and_branch
    concurrency = WORKFLOW.fetch("concurrency")
    assert_equal "goreleaser-automerge-${{ github.event.workflow_run.head_repository.id }}-" \
                 "${{ github.event.workflow_run.head_branch }}", concurrency.fetch("group")
    assert_equal false, concurrency.fetch("cancel-in-progress")
  end

  def test_unrelated_branches_skip_without_requesting_a_merge
    ["dependabot/github_actions/actions/checkout-7.0.1", "codex/security-guidance"].each do |branch|
      assert_result(:skip, branch: branch)
    end
  end

  def test_unrelated_branch_without_pr_context_skips
    assert_result(:skip, branch: "contributor/update-docs", number: "", api_status: "1")
  end

  def test_ordinary_author_with_release_branch_name_skips
    @pr[:author][:login] = "contributor"
    assert_result(:skip)
  end

  def test_all_supported_release_recipes_remain_eligible
    { "openai" => "Casks/openai.rb", "orchard" => "Formula/orchard.rb",
      "softnet" => "Formula/softnet.rb", "tart-guest-agent" => "Formula/tart-guest-agent.rb",
      "tart" => "Formula/tart.rb" }.each do |tool, path|
      @pr[:headRefName] = "#{tool}-1.2.3"
      @pr[:files][0][:path] = path
      assert_result(:merge, branch: @pr[:headRefName], diff: path)
    end
  end

  def test_reusable_openai_branch_is_eligible
    assert_result(:merge)
  end

  def test_other_non_versioned_release_branches_are_rejected
    ["openai-update-extra", "openai-other", "orchard-update", "tart-update"].each do |branch|
      @pr[:headRefName] = branch
      assert_result(:fail, branch: branch)
    end
  end

  def test_release_pr_must_still_match_the_validated_commit
    @pr[:headRefOid] = "b" * 40
    assert_result(:fail)
  end

  def test_release_pr_must_still_have_successful_validation
    @pr[:statusCheckRollup][0][:conclusion] = "FAILURE"
    assert_result(:fail)
  end

  def test_release_pr_must_still_have_only_the_expected_file
    @pr[:files] << { path: "README.md", changeType: "MODIFIED" }
    assert_result(:fail)
  end

  def test_diff_must_still_match_the_expected_file
    assert_result(:fail, diff: "README.md")
  end

  def test_api_failure_does_not_become_a_successful_skip
    assert_result(:fail, api_status: "1")
  end

  def test_missing_pr_context_does_not_request_a_merge
    assert_result(:fail, number: "")
  end

  def test_app_token_job_requires_verified_pr_output
    job = WORKFLOW.fetch("jobs").fetch("automerge")
    assert_equal "verify", job.fetch("needs")
    assert_equal "needs.verify.outputs.pr-number != ''", job.fetch("if")
  end

  def test_merge_waits_for_required_checks_and_uses_the_validated_head
    job = WORKFLOW.fetch("jobs").fetch("automerge")
    assert_equal 20, job.fetch("timeout-minutes")
    steps = job.fetch("steps")
    assert_equal ["Wait for required checks", "Create GoReleaser app token", "Squash merge validated release PR"],
                 steps.map { |entry| entry.fetch("name") }
    wait, _, merge = steps
    assert_equal "${{ github.token }}", wait.fetch("env").fetch("GH_TOKEN")
    assert_equal "read", job.fetch("permissions").fetch("checks")
    assert_equal "read", job.fetch("permissions").fetch("pull-requests")
    [wait, merge].each do |step|
      assert_equal "${{ needs.verify.outputs.pr-number }}", step.fetch("env").fetch("PR_NUMBER")
    end
    [wait, merge].each do |step|
      assert_equal "${{ github.event.workflow_run.head_sha }}", step.fetch("env").fetch("VALIDATED_SHA")
    end

    [0, 1, 8].each { |check_status| assert_merge_result(["success"], check_status: check_status) }
  end

  def test_codeql_can_register_after_validation_and_finish_later
    assert_merge_result([nil, "queued", "in_progress", "skipped", "success"])
  end

  def test_unrelated_failure_does_not_block_trusted_codeql
    assert_merge_result(["success"], extra_runs: [codeql_run("failure", app_id: 123)])
  end

  def test_only_the_expected_codeql_run_can_satisfy_the_gate
    other_runs = [
      codeql_run("success", app_id: 123),
      codeql_run("success", app_id: nil),
      codeql_run("success", head_sha: "b" * 40),
      codeql_run("success").merge(name: "Other"),
    ]
    assert_merge_result([nil, "in_progress", "success"], extra_runs: other_runs)
  end

  def test_failed_or_cancelled_codeql_stops_without_merging
    %w[failure cancelled timed_out action_required startup_failure stale].each do |conclusion|
      assert_merge_result([conclusion], extra_runs: [codeql_run("success", app_id: 123)], checks_attempted: false)
    end
  end

  def test_trusted_codeql_failure_takes_precedence_across_pages
    assert_merge_result(["success"], extra_runs: [codeql_run("failure")], checks_attempted: false)
  end

  def test_changed_head_while_waiting_stops_without_merging
    assert_merge_result([nil, "success"], heads: ["a" * 40, "b" * 40], checks_attempted: false)
  end

  def test_check_snapshot_api_error_stops_without_merging
    assert_merge_result(["success"], api_status: "1", checks_attempted: false)
  end

  def test_check_runs_api_error_stops_without_merging
    assert_merge_result(["success"], runs_status: "1", checks_attempted: false)
  end

  private

  def codeql_run(state, app_id: 57789, head_sha: "a" * 40)
    pending = %w[queued in_progress].include?(state)
    { name: "CodeQL", app: { id: app_id }, head_sha: head_sha,
      status: pending ? state : "completed", conclusion: pending ? nil : state }
  end

  def assert_merge_result(codeql_states, check_status: 0, heads: nil, api_status: "0", runs_status: "0",
                          extra_runs: [], checks_attempted: true)
    steps = WORKFLOW.fetch("jobs").fetch("automerge").fetch("steps")
    wait, _, merge = steps
    Dir.mktmpdir("homebrew-merge-test") do |directory|
      arguments = File.join(directory, "arguments.jsonl")
      snapshots = File.join(directory, "snapshots.json")
      counter = File.join(directory, "counter")
      File.write(counter, "0")
      rows = codeql_states.each_with_index.map do |state, index|
        pages = [{ check_runs: state ? [codeql_run(state)] : [] }]
        pages.unshift(check_runs: extra_runs) unless extra_runs.empty?
        { headRefOid: heads ? heads[index] : "a" * 40, pages: pages }
      end
      File.write(snapshots, JSON.generate(rows))
      env = { "PR_NUMBER" => "123", "REPO" => "example/tap", "VALIDATED_SHA" => "a" * 40,
              "MERGE_ARGUMENTS" => arguments, "CHECK_STATUS" => check_status.to_s, "GH_TOKEN" => "",
              "SNAPSHOTS" => snapshots, "COUNTER" => counter, "API_STATUS" => api_status, "RUNS_STATUS" => runs_status }
      stub = <<~'BASH'
        record() {
          ruby -rjson -e 'File.open(ENV.fetch("MERGE_ARGUMENTS"), "a") { |f| f.puts(JSON.generate(ARGV)) }' -- "$@"
        }
        gh() {
          record "$@"
          case "$1 $2" in
            "pr view")
              if [ "$API_STATUS" != "0" ]; then return "$API_STATUS"; fi
              index=$(cat "$COUNTER")
              echo "$((index + 1))" > "$COUNTER"
              jq -er --argjson i "$index" '.[$i].headRefOid' "$SNAPSHOTS"
              ;;
            "api --paginate")
              if [ "$RUNS_STATUS" != "0" ]; then return "$RUNS_STATUS"; fi
              jq -ec --argjson i "$(cat "$COUNTER")" '.[$i - 1].pages' "$SNAPSHOTS"
              ;;
            "pr checks") return "$CHECK_STATUS" ;;
            "pr merge") return 0 ;;
            *) return 99 ;;
          esac
        }
        sleep() { record sleep "$@"; }
      BASH
      stdout, stderr, status = Open3.capture3(env, "bash", "-c", stub + wait.fetch("run") + "\n" + merge.fetch("run"))
      merge_expected = checks_attempted && check_status.zero?
      assert_equal merge_expected, status.success?, "#{stdout}\n#{stderr}"
      expected = []
      checks_url = "repos/example/tap/commits/#{env.fetch("VALIDATED_SHA")}/check-runs" \
                   "?check_name=CodeQL&app_id=57789&filter=latest&per_page=100"
      codeql_states.each_index do |index|
        expected << ["pr", "view", "123", "--repo", "example/tap", "--json", "headRefOid", "--jq", ".headRefOid"]
        if api_status == "0" && rows[index][:headRefOid] == env.fetch("VALIDATED_SHA")
          expected << ["api", "--paginate", "--slurp", checks_url]
        end
        expected << ["sleep", "10"] if index < codeql_states.length - 1
      end
      if checks_attempted
        expected << ["pr", "checks", "123", "--repo", "example/tap",
                     "--required", "--watch", "--fail-fast", "--interval", "10"]
      end
      if merge_expected
        expected << ["pr", "merge", "123", "--repo", "example/tap", "--squash", "--admin",
                     "--delete-branch", "--match-head-commit", "a" * 40]
      end
      assert_equal expected, File.readlines(arguments).map { |line| JSON.parse(line) }
    end
  end

  def assert_result(expected, branch: "openai-update", diff: "Casks/openai.rb", api_status: "0", number: "123")
    Dir.mktmpdir("homebrew-automerge-test") do |directory|
      fixture = File.join(directory, "pr.json")
      output = File.join(directory, "output")
      File.write(fixture, JSON.generate(@pr))
      File.write(output, "")
      env = { "PR_NUMBER" => number, "REPO" => "example/tap", "VALIDATED_HEAD_BRANCH" => branch,
              "VALIDATED_SHA" => "a" * 40, "GITHUB_OUTPUT" => output, "PR_FIXTURE" => fixture,
              "PR_DIFF" => diff, "API_STATUS" => api_status, "GH_TOKEN" => "" }
      # The workflow runs Bash, so replace its gh command at the process boundary.
      # No GitHub request, app token creation, or merge is allowed by this fixture.
      stub = <<~'BASH'
        gh() {
          case "$1 $2" in
            "pr view") cat "$PR_FIXTURE"; return "$API_STATUS" ;;
            "pr diff") printf '%s\n' "$PR_DIFF" ;;
            *) return 99 ;;
          esac
        }
      BASH
      stdout, stderr, status = Open3.capture3(env, "bash", "-c", stub + VERIFY)
      assert_equal expected != :fail, status.success?, "#{branch}: #{stdout}\n#{stderr}"
      assert_equal(expected == :merge ? "pr-number=123\n" : "", File.read(output))
    end
  end
end
