# Result: v0.2.0 release-draft annotated tag object payload fix

Status: **PASS** (local targeted verification and full CRuby 4.1.0 check);
the fix changes release control code, so a new release source commit, main CI
and regenerated release candidate with fresh explicit Gate 1 approval are
required. Candidate run `53243588532` and its Gate 1 approval are bound to
the prior source commit and are not reused.

Issue: #154 — v0.2.0 release preparation and Gate 1 verification; discovered
during the authorized `release.yml` `mode=release-draft` execution for
candidate run `53243588532`.

## Reproduction

- Date: 2027-01-02 (UTC); host: macOS arm64 (local targeted check); observed
  failure on standard GitHub-hosted `ubuntu-24.04` x86-64 runner.
- Failure observation:
  - Workflow run: https://github.com/ttbc-dev/aot_mcp/actions/runs/53287721493
  - `preflight` job `165024901847`: PASS
  - `staging-check` job `165024984200`: PASS
  - protected `release` environment approval recorded via pending deployments
  - `publish-draft` job `165025060763`: FAIL at
    `release-candidate: FAIL - gh api repos/ttbc-dev/aot_mcp/git/tags failed
    (exit 1): gh: Invalid request.`
  - No annotated tag `v0.2.0`, Draft Release, or release assets were created
    (ref checks confirmed 404); no final publication occurred.
- Root cause: `ReleaseCandidate.gh_create_tag_object` sent a nested
  `object: {"type":"commit","sha":...}` request to GitHub's
  `POST /repos/{owner}/{repo}/git/tags` API, which requires `object` to be
  the object SHA string and a separate top-level `type: "commit"` field.
  The fake `gh` in `test/cruby_only/release_candidate_test.rb` accepted and
  echoed the nested shape, so the mock test did not catch the invalid
  request payload.
- Read-only audit of remaining publish-draft API usage:
  - annotated tag ref creation (`POST git/refs` with `ref` + `sha`) matches
    the GitHub API shape;
  - draft release creation (`POST releases` with `tag_name`,
    `target_commitish`, `name`, `body`, `draft`, `prerelease`) matches;
  - release asset upload/download argument shapes and binary download were
    checked locally against the public v0.1.1 `LICENSE-MIT` asset
    (`gh api -H "Accept: application/octet-stream" ...` returned 1,061 raw
    bytes matching SHA256 `dca28a81…f8df`).
- Exact local commands:

```sh
R41=$HOME/.local/share/mise/installs/ruby/4.1.0/bin/ruby
RUBY="$R41" "$R41" test/cruby_only/release_candidate_test.rb
RUBY="$R41" "$R41" tools/check.rb
```

- Input/fixture provenance: repository-authored control code/test fixture
  only; no third-party code/fixtures added and no golden file regenerated.

## Fix

- `tools/release_candidate.rb` `gh_create_tag_object`: send
  `"object" => source_commit` and `"type" => "commit"` (instead of the
  nested object), keeping the tag name, message and tagger fields.
- `test/cruby_only/release_candidate_test.rb` fake `gh`: validate the
  `POST git/tags` request shape strictly (flat SHA `object` + top-level
  `type == "commit"` + tagger hash) and reject invalid requests with HTTP
  422; construct the GET tag object response with the expected nested
  `object: {"type":"commit","sha":...}` shape.
- No product source (`lib/**`, `examples/**`), package bytes, toolchain pin
  or dependency changed.

## Observations

| Check | Expected | Actual | Result | Evidence path |
| --- | --- | --- | --- | --- |
| Authorized `release.yml` run `53287721493` | Create annotated tag + Draft Release from approved candidate | preflight PASS, staging-check PASS, environment approved; publish-draft failed on malformed `git/tags` payload; no tag/draft created | FAIL (diagnosed and fixed) | GitHub Actions run `53287721493` / #154 |
| Local release candidate/promotion controls after fix | Tag payload accepted by strict fake gh; full promotion/negative controls pass | `release_candidate_test: PASS` (exit 0) | PASS | [test/cruby_only/release_candidate_test.rb](../../test/cruby_only/release_candidate_test.rb), [tools/release_candidate.rb](../../tools/release_candidate.rb) |
| Local full CRuby 4.1.0 check after fix | All syntax/smoke/probes/product/pins/gemspec/self-tests/public API/doc links green | `check: all green` recorded in #154 | PASS | [tools/check.rb](../../tools/check.rb) |
| New source commit main CI + regenerated candidate | Required main CI green and byte-bound candidate from new source commit | NOT RUN in this record; tracked in #154 (prior candidate `53243588532` at `9f72ba8` is not reused after source change) | NOT RUN | Issue #154 |

## Compatibility and maintenance cost

- The fix is limited to the annotated tag object request payload and its
  mock-API validation. Publication authority, approval digest binding,
  protected environment and worktree/candidate isolation are unchanged.
- Because `tools/release_candidate.rb` and its test changed, the release
  source commit changes; the prior candidate `53243588532` and its Gate 1
  approval cannot authorize promotion after the source change. A new source
  commit, main CI, regenerated candidate, verification and fresh explicit
  Gate 1 approval are required.

## Bounded conclusion

The second hosted draft-promotion failure was a deterministic GitHub API
request-shape defect in the new annotated-tag creation control, not a
product or candidate artifact verification failure. The payload is fixed and
strictly covered by the local fake-API test; no tag, Draft Release, GitHub
Release or RubyGems publication was created. New source commit CI and
regenerated candidate verification remain to be recorded in #154.
