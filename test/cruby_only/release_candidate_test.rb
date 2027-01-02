#!/usr/bin/env ruby
# frozen_string_literal: true

# Byte-bound release candidate generation and promotion controls (issue
# #126). Exercises tools/release_candidate.rb and the approval package
# contract against fabricated two-target native staging + a real fixture
# gem, with fake gh/gem executables only: no network, no tag/release/
# registry mutation and no credential use. Covers read-only candidate
# validation, deterministic canonical approval digest, negative controls
# (wrong/missing/expired/altered/overridden/ineligible), separate GitHub
# draft promotion (annotated tag + draft only, safe retry, conflicts,
# downloaded byte verification) and RubyGems promotion (explicit channel
# authorization, published GitHub prerequisite, exact gem bytes,
# already-published/conflict handling, credential redaction).
#
# Prints "release_candidate_test: PASS" only when every control holds.

require "digest"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

require_relative "../../tools/release_approval"
require_relative "../../tools/release_candidate"
require_relative "../../tools/release_build"
require_relative "../../tools/release_promote"
require_relative "../../tools/gem_package"
require_relative "../../tools/gem_release"
require_relative "../../tools/dist_candidate_check"
require_relative "../../tools/test_discovery"

Encoding.default_external = Encoding::UTF_8

TEST_ROOT = File.expand_path("../..", __dir__)
TOOL = File.join(TEST_ROOT, "tools", "release_candidate.rb")
RUBY_BIN = RbConfig.ruby
FAILED = []
SEED_TIME = "2026-12-30T00:00:00Z"
CHECK_TIME = "2026-12-31T00:00:00Z"
EXPIRED_TIME = "2027-01-10T00:00:00Z"

def report(name, ok, detail = nil)
  puts format("  %s %s%s", ok ? "ok  " : "FAIL", name, detail && !ok ? " — #{detail}" : "")
  FAILED << name unless ok
end

def sha256_file(path)
  Digest::SHA256.file(path).hexdigest
end

def write_json(path, doc)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, JSON.pretty_generate(doc) + "\n")
  path
end

def run_tool(script, *args, env: {}, chdir: TEST_ROOT)
  Open3.capture3({ "RUBY" => RUBY_BIN }.merge(env),
                 RUBY_BIN, script, *args, chdir: chdir)
end

def run_candidate(*args, env: {}, chdir: TEST_ROOT)
  run_tool(TOOL, *args, env: env, chdir: chdir)
end

def git_run(repo, *args)
  Open3.capture3("git", "-C", repo, "-c", "user.email=t@example.com",
                 "-c", "user.name=t", "-c", "commit.gpgsign=false", *args)
end

def copy_file(src, dest)
  FileUtils.mkdir_p(File.dirname(dest))
  FileUtils.cp(src, dest)
end

def create_fixture(dir, version: "0.2.0", tag: "v0.2.0")
  repo = File.join(dir, "repo")
  FileUtils.mkdir_p(repo)
  # Copy the real product allowlist + gemspec/packaging/legal files so
  # the fixture exercises the actual gem builder surface.
  File.readlines(File.join(TEST_ROOT, "packaging/gem_files.txt"), chomp: true)
      .map(&:strip).reject { |l| l.empty? || l.start_with?("#") }.each do |rel|
    copy_file(File.join(TEST_ROOT, rel), File.join(repo, rel))
  end
  %w[packaging/gem_files.txt aot_mcp.gemspec README.dist.txt].each do |rel|
    copy_file(File.join(TEST_ROOT, rel), File.join(repo, rel))
  end
  Dir.glob(File.join(TEST_ROOT, "licenses/*.txt")).each do |src|
    copy_file(src, File.join(repo, "licenses", File.basename(src)))
  end
  Dir.glob(File.join(TEST_ROOT, "lib/**/*.rb")).each do |src|
    rel = src.delete_prefix("#{TEST_ROOT}/")
    copy_file(src, File.join(repo, rel))
  end
  copy_file(File.join(TEST_ROOT, "examples/stdio_server.rb"), File.join(repo, "examples/stdio_server.rb"))
  copy_file(File.join(TEST_ROOT, "examples/stdio_server/session.jsonl"),
            File.join(repo, "examples/stdio_server/session.jsonl"))
  Dir.glob(File.join(TEST_ROOT, "examples/stdio_server/tools/*.rb")).each do |src|
    copy_file(src, File.join(repo, "examples/stdio_server/tools", File.basename(src)))
  end
  copy_file(File.join(TEST_ROOT, "docs/pins/toolchain.json"), File.join(repo, "docs/pins/toolchain.json"))
  File.write(File.join(repo, "lib/aot_mcp/version.rb"),
             "module AotMCP\n  VERSION = \"#{version}\"\nend\n")
  FileUtils.mkdir_p(File.join(repo, "docs/release-notes"))
  File.write(File.join(repo, "docs/release-notes/#{tag}.md"),
             "# aot_mcp #{version}\n\nFixture release notes for #{tag}.\n")
  FileUtils.mkdir_p(File.join(repo, "test"))
  File.write(File.join(repo, "test/a_test.rb"), "# fixture test\n")
  File.write(File.join(repo, "test/b_test.rb"), "# fixture test\n")
  _, err, st = git_run(repo, "init", "-q")
  raise "fixture git init failed: #{err}" unless st.success?
  _, err, st = git_run(repo, "checkout", "-q", "-b", "main")
  raise "fixture branch failed: #{err}" unless st.success?
  _, err, st = git_run(repo, "add", "-A")
  raise "fixture add failed: #{err}" unless st.success?
  _, err, st = git_run(repo, "commit", "-q", "-m", "reviewed candidate")
  raise "fixture commit failed: #{err}" unless st.success?
  parent = git_run(repo, "rev-parse", "HEAD~1")[0].strip rescue ""
  _, err, st = git_run(repo, "commit", "--allow-empty", "-q", "-m", "reviewed candidate head")
  raise "fixture head commit failed: #{err}" unless st.success?
  commit = git_run(repo, "rev-parse", "HEAD")[0].strip
  parent = git_run(repo, "rev-parse", "HEAD~1")[0].strip
  { repo: repo, commit: commit, parent_commit: parent, version: version, tag: tag,
    pins: ReleaseBuild.expected_pins(repo) }
end

def copy_legal_files(repo)
  %w[LICENSE-MIT LICENSE-APACHE NOTICE THIRD_PARTY.md README.dist.txt].each do |rel|
    FileUtils.cp(File.join(TEST_ROOT, rel), File.join(repo, rel))
  end
  FileUtils.mkdir_p(File.join(repo, "licenses"))
  Dir.glob(File.join(TEST_ROOT, "licenses/*.txt")).sort.each do |src|
    FileUtils.cp(src, File.join(repo, "licenses", File.basename(src)))
  end
end

HOST_COMPILE_COMMAND = "/Users/runner/.local/spinel-master-22e95820/bin/spinel examples/stdio_server.rb -I lib -o build/bin/mcp-example-server"
PORTABLE_COMPILE_COMMAND = "spinel examples/stdio_server.rb -I lib -o build/bin/mcp-example-server"

def build_fixture_package(info, target_label, out_dir)
  spec = ReleaseBuild::TARGETS[target_label]
  version = info[:version]
  pins = info[:pins]
  name = "mcp-example-server-#{version}-#{spec['os']}-#{spec['arch']}"
  parent = File.join(out_dir, "pkg-#{target_label}")
  staging = File.join(parent, name)
  FileUtils.mkdir_p(File.join(staging, "bin"))
  FileUtils.mkdir_p(File.join(staging, "examples/stdio_server/tools"))
  FileUtils.mkdir_p(File.join(staging, "licenses"))
  FileUtils.cp_r(File.join(info[:repo], "lib/."), File.join(staging, "lib"))
  FileUtils.cp(File.join(info[:repo], "examples/stdio_server.rb"),
               File.join(staging, "examples/stdio_server.rb"))
  Dir.glob(File.join(info[:repo], "examples/stdio_server/tools/*.rb")).each do |src|
    FileUtils.cp(src, File.join(staging, "examples/stdio_server/tools", File.basename(src)))
  end
  FileUtils.cp(File.join(info[:repo], "examples/stdio_server/session.jsonl"),
               File.join(staging, "examples/session.jsonl"))
  binary = File.join(staging, "bin/mcp-example-server")
  File.write(binary, "fake-#{target_label}-binary\n")
  File.chmod(0o755, binary)
  copy_legal_files(staging)
  FileUtils.rm_f(File.join(staging, "README.dist.txt"))
  FileUtils.cp(File.join(TEST_ROOT, "README.dist.txt"), File.join(staging, "README.txt"))
  bin_sha = sha256_file(binary)
  bin_bytes = File.size(binary)
  tree_sha = ReleaseBuild.source_tree_sha256(staging)
  pin_commit = pins["spinel_commit"]
  pin_ref = pins["spinel_ref"]
  pin_short = pin_commit[0, 8]
  file_type = target_label == "darwin-arm64" ?
    "Mach-O 64-bit executable arm64" : "ELF 64-bit LSB executable, x86-64"
  manifest = {
    "schema" => "aot_mcp-dist-manifest/1",
    "kind" => "build",
    "recorded_at" => "2026-12-26T00:00:00Z",
    "artifact" => {
      "name" => name, "version" => version,
      "version_source" => "lib/aot_mcp/version.rb AotMCP::VERSION"
    },
    "source" => {
      "git_commit" => info[:commit], "tree_clean" => true,
      "server_source" => "examples/stdio_server.rb",
      "library_sources" => "lib/**/*.rb",
      "source_tree_sha256" => tree_sha
    },
    "toolchain" => {
      "pin_ref" => pin_ref, "pin_commit" => pin_commit,
      "resolved_bin" => "~/.local/spinel-#{pin_ref}/bin/spinel",
      "resolved_bin_sha256" => "a" * 64,
      "version_output" => "spinel unreleased (#{pin_short}) [fake cc]",
      "compile_command" => HOST_COMPILE_COMMAND
    },
    "target" => { "os" => spec["os"], "arch" => spec["arch"], "file_type" => file_type },
    "pins" => {
      "protocol_revision" => pins["protocol_revision"],
      "cruby_development" => pins["cruby_development"],
      "cruby_minimum_series" => pins["cruby_minimum_series"],
      "spinel_commit" => pin_commit
    },
    "binary_sha256" => bin_sha
  }
  write_json(File.join(staging, "manifest.json"), manifest)
  tarball = File.join(out_dir, "#{name}.tar.gz")
  _, terr, tst = Open3.capture3("tar", "-czf", tarball, "-C", parent, name)
  raise "fixture tar failed: #{terr}" unless tst.success?
  {
    target: target_label, spec: spec, name: name, archive_name: File.basename(tarball),
    path: tarball, bytes: File.size(tarball), tar_sha: sha256_file(tarball),
    binary_sha: bin_sha, binary_bytes: bin_bytes, tree_sha: tree_sha,
    manifest: manifest, build_command: manifest.dig("toolchain", "compile_command")
  }
end

def make_candidate_doc(pkg, info)
  {
    "schema" => DistCandidate::SCHEMA,
    "kind" => "candidate",
    "recorded_at" => "2026-12-26T00:00:00Z",
    "platform" => { "system" => pkg[:spec]["system"], "machine" => pkg[:spec]["machine"] },
    "version" => info[:version],
    "pins" => info[:pins],
    "build_command" => ReleaseBuild.portable_build_command(pkg[:build_command]),
    "source_git_commit" => info[:commit],
    "artifact_source_git_commit" => info[:commit],
    "artifact_source_tree_sha256" => pkg[:tree_sha],
    "artifact" => {
      "tarball" => pkg[:archive_name],
      "tarball_sha256" => pkg[:tar_sha],
      "tarball_bytes" => pkg[:bytes],
      "binary_sha256" => pkg[:binary_sha],
      "binary_bytes" => pkg[:binary_bytes]
    }
  }
end

def check_entries(pkg, info)
  ReleasePromote::REQUIRED_VERIFICATION_CHECKS.map do |name|
    {
      "name" => name, "status" => "PASS",
      "verified_tarball_sha256" => pkg[:tar_sha],
      "verified_binary_sha256" => pkg[:binary_sha],
      "verified_source_tree_sha256" => pkg[:tree_sha],
      "verified_source_git_commit" => info[:commit]
    }
  end
end

def make_verification_doc(pkg, info, candidate_sha)
  {
    "schema" => DistCandidate::SCHEMA,
    "kind" => "verification",
    "recorded_at" => "2026-12-26T00:00:00Z",
    "platform" => { "system" => pkg[:spec]["system"], "machine" => pkg[:spec]["machine"] },
    "version" => info[:version],
    "pins" => info[:pins],
    "build_command" => ReleaseBuild.portable_build_command(pkg[:build_command]),
    "source_git_commit" => info[:commit],
    "artifact_source_git_commit" => info[:commit],
    "artifact_source_tree_sha256" => pkg[:tree_sha],
    "artifact" => {
      "tarball" => pkg[:archive_name],
      "tarball_sha256" => pkg[:tar_sha],
      "tarball_bytes" => pkg[:bytes],
      "binary_sha256" => pkg[:binary_sha],
      "binary_bytes" => pkg[:binary_bytes]
    },
    "integrity" => {
      "tarball_sha256_before" => pkg[:tar_sha],
      "tarball_sha256_after" => pkg[:tar_sha],
      "binary_sha256_before" => pkg[:binary_sha],
      "binary_sha256_after" => pkg[:binary_sha],
      "source_tree_sha256_before" => pkg[:tree_sha],
      "source_tree_sha256_after" => pkg[:tree_sha],
      "unchanged" => true
    },
    "candidate_manifest" => { "path" => "candidate-manifest.json", "sha256" => candidate_sha },
    "required" => true,
    "checks" => check_entries(pkg, info)
  }
end

def make_aggregate_doc(pkg, info, inventory_sha, cases)
  {
    "schema" => "aot_mcp-evidence-report/1",
    "kind" => "aggregate",
    "verdict" => "PASS",
    "candidate" => {
      "tarball_sha256" => pkg[:tar_sha],
      "binary_sha256" => pkg[:binary_sha],
      "source_tree_sha256" => pkg[:tree_sha],
      "artifact_source_git_commit" => info[:commit],
      "version" => info[:version],
      "platform_system" => pkg[:spec]["system"],
      "platform_machine" => pkg[:spec]["machine"],
      "pins" => info[:pins]
    },
    "inventory" => { "path" => "inventory.json", "sha256" => inventory_sha, "required" => cases.sort, "optional" => [] },
    "checks" => cases.map do |name|
      {
        "name" => name, "gate" => "verification", "status" => "PASS",
        "report" => "verification-manifest.json",
        "verified_tarball_sha256" => pkg[:tar_sha],
        "verified_binary_sha256" => pkg[:binary_sha],
        "verified_source_tree_sha256" => pkg[:tree_sha],
        "verified_source_git_commit" => info[:commit]
      }
    end
  }
end

def make_native_doc(pkg, info, entries)
  {
    "schema" => "aot_mcp-native-test-report/1",
    "kind" => "gate",
    "status" => "PASS",
    "verdict" => "PASS",
    "platform" => { "system" => pkg[:spec]["system"], "machine" => pkg[:spec]["machine"] },
    "pins" => info[:pins],
    "source_git_commit" => info[:commit],
    "source_tree_sha256" => pkg[:tree_sha],
    "compiler" => { "version" => "spinel unreleased (#{info[:pins]['spinel_commit'][0, 8]}) [fake cc]" },
    "entries_discovered" => entries.size,
    "cases" => entries.to_h { |e| [e, "PASS"] },
    "failures" => [],
    "exit_status" => 0
  }
end

def stage_native_fixture(dir, info)
  artifacts_dir = File.join(dir, "native-artifacts")
  evidence_dir = File.join(dir, "native-evidence")
  targets = {}
  entries = TestDiscovery.entries(info[:repo])
  cases = ReleasePromote::REQUIRED_VERIFICATION_CHECKS
  inventory_path = File.join(dir, "inventory.json")
  write_json(inventory_path, {
    "schema" => "aot_mcp-evidence-inventory/1",
    "cases" => cases.map { |name| { "name" => name, "required" => true } }
  })
  inventory_sha = sha256_file(inventory_path)
  ReleaseBuild::TARGET_ORDER.each do |label|
    pkg = build_fixture_package(info, label, File.join(artifacts_dir, label))
    target_dir = File.join(artifacts_dir, label)
    FileUtils.mkdir_p(target_dir)
    candidate_path = write_json(File.join(target_dir, "candidate-manifest.json"), make_candidate_doc(pkg, info))
    candidate_sha = sha256_file(candidate_path)
    target_ev = File.join(evidence_dir, label)
    FileUtils.mkdir_p(target_ev)
    write_json(File.join(target_ev, "verification-manifest.json"), make_verification_doc(pkg, info, candidate_sha))
    write_json(File.join(target_ev, "aggregate.json"), make_aggregate_doc(pkg, info, inventory_sha, cases))
    write_json(File.join(target_ev, "native-report.json"), make_native_doc(pkg, info, entries))
    targets[label] = {
      artifact: pkg[:path], candidate: candidate_path,
      verification: File.join(target_ev, "verification-manifest.json"),
      aggregate: File.join(target_ev, "aggregate.json"),
      native_report: File.join(target_ev, "native-report.json")
    }
  end
  readiness_path = File.join(dir, "readiness", "m3-readiness-report.json")
  out, err, st = run_tool(
    File.join(TEST_ROOT, "tools/m3_readiness_gate.rb"),
    "--repo", info[:repo], "--inventory", inventory_path,
    "--target", "darwin-arm64=#{targets['darwin-arm64'][:aggregate]},#{targets['darwin-arm64'][:native_report]}",
    "--target", "linux-x86_64=#{targets['linux-x86_64'][:aggregate]},#{targets['linux-x86_64'][:native_report]}",
    "--out", readiness_path, "--require"
  )
  raise "fixture readiness failed: #{out}#{err}" unless st.success? && File.file?(readiness_path)
  staging = File.join(dir, "native-staging")
  args = [
    "--repo", info[:repo], "--version", info[:version], "--tag", info[:tag],
    "--source-commit", info[:commit], "--mode", "release-draft",
    "--readiness", readiness_path, "--inventory", inventory_path,
    "--staging", staging
  ]
  ReleaseBuild::TARGET_ORDER.each do |label|
    p = targets[label]
    args += [
      "--artifact", "#{label}=#{p[:artifact]}",
      "--candidate", "#{label}=#{p[:candidate]}",
      "--verification", "#{label}=#{p[:verification]}",
      "--aggregate", "#{label}=#{p[:aggregate]}",
      "--native-report", "#{label}=#{p[:native_report]}"
    ]
  end
  out, err, st = run_tool(File.join(TEST_ROOT, "tools/release_promote.rb"), *args)
  raise "fixture native promote failed: #{out}#{err}" unless st.success? && File.directory?(staging)
  staging
end

def stage_gem_fixture(dir, info)
  built = GemPackage.build(
    repo: info[:repo], out_dir: File.join(dir, "gem-build"),
    version: info[:version], tag: info[:tag], source_commit: info[:commit]
  )
  gem_info = built["info"]
  gem_identity = {
    version: info[:version],
    sha256: gem_info.dig("artifact", "sha256"),
    bytes: gem_info.dig("artifact", "bytes")
  }
  pins = JSON.parse(File.read(File.join(info[:repo], "docs/pins/toolchain.json")))
  pin_by_series = pins.dig("cruby", "supported_series").to_h { |e| [e["series"], e["latest_patch"]] }
  report_paths = []
  pins.dig("cruby", "supported_series").sort_by { |e| e["series"] }.each do |entry|
    version = pin_by_series.fetch(entry["series"])
    path = File.join(dir, "gem-build", "install-report-#{version}.json")
    all_checks = GemRelease::REQUIRED_CHECKS.to_h { |name| [name, "PASS"] }
    write_json(path, {
      "schema" => "aot_mcp-gem-install-report/1",
      "kind" => "verification",
      "recorded_at" => SEED_TIME,
      "details" => {
        "ruby" => { "version" => version, "description" => "ruby #{version}" },
        "gem" => {
          "filename" => "aot_mcp-#{info[:version]}.gem",
          "version" => info[:version],
          "sha256" => gem_identity[:sha256],
          "bytes" => gem_identity[:bytes]
        }
      },
      "checks" => all_checks,
      "verdict" => "PASS"
    })
    report_paths << path
  end
  staging = File.join(dir, "gem-staging")
  args = [
    "stage", "--repo", info[:repo], "--gem", built["gem"],
    "--manifest", built["manifest"], "--version", info[:version],
    "--tag", info[:tag], "--source-commit", info[:commit], "--out", staging
  ]
  report_paths.each { |p| args += ["--install-report", p] }
  out, err, st = run_tool(File.join(TEST_ROOT, "tools/gem_release.rb"), *args)
  raise "fixture gem stage failed: #{out}#{err}" unless st.success? && File.directory?(staging)
  [staging, gem_identity]
end

def write_verification_records(dir, info)
  pins = JSON.parse(File.read(File.join(info[:repo], "docs/pins/toolchain.json")))
  versions = pins.dig("cruby", "supported_series").map { |e| e["latest_patch"] }
  oracle_version = pins.dig("cruby", "semantic_oracle", "version")
  root = File.join(dir, "verification-records")
  paths = []
  versions.sort_by { |v| v.split(".").map(&:to_i) }.each do |rv|
    path = write_json(File.join(root, "cruby-#{rv}.json"), {
      "schema" => ReleaseApproval::VERIFICATION_RECORD_SCHEMA,
      "kind" => "cruby-matrix",
      "version" => info[:version],
      "tag" => info[:tag],
      "source_git_commit" => info[:commit],
      "status" => "PASS",
      "ruby_version" => rv,
      "check" => "tools/check.rb",
      "includes" => %w[license-notice-provenance release-automation product-tests],
      "recorded_at" => SEED_TIME
    })
    paths << path
  end
  oracle = write_json(File.join(root, "oracle-#{oracle_version}.json"), {
    "schema" => ReleaseApproval::VERIFICATION_RECORD_SCHEMA,
    "kind" => "frozen-string-literal-oracle",
    "version" => info[:version],
    "tag" => info[:tag],
    "source_git_commit" => info[:commit],
    "status" => "PASS",
    "ruby_version" => oracle_version,
    "rubyopt" => "--enable-frozen-string-literal",
    "check" => "tools/check.rb",
    "recorded_at" => SEED_TIME
  })
  gem = write_json(File.join(root, "gem-packaging-controls.json"), {
    "schema" => ReleaseApproval::VERIFICATION_RECORD_SCHEMA,
    "kind" => "gem-packaging-controls",
    "version" => info[:version],
    "tag" => info[:tag],
    "source_git_commit" => info[:commit],
    "status" => "PASS",
    "check" => "gem_packaging_test.rb,gem_release_test.rb,release_candidate_test.rb",
    "recorded_at" => SEED_TIME
  })
  paths + [oracle, gem]
end

def stage_package(dir, info, native_staging, gem_staging, records, out_name: "candidate", extra: [])
  out = File.join(dir, out_name)
  args = [
    "stage", "--repo", info[:repo], "--version", info[:version],
    "--tag", info[:tag], "--source-commit", info[:commit],
    "--repository", ReleaseApproval::REPOSITORY,
    "--run-id", "4242", "--run-attempt", "1",
    "--run-url", "https://github.com/ttbc-dev/aot_mcp/actions/runs/4242",
    "--ref", "refs/heads/main", "--event-name", "workflow_dispatch",
    "--github-sha", info[:commit],
    "--recorded-at", SEED_TIME, "--now", CHECK_TIME,
    "--retention-days", "14", "--max-age-hours", "168",
    "--native-staging", native_staging, "--gem-staging", gem_staging,
    "--artifact-id", "native=101", "--artifact-id", "gem=202",
    "--artifact-list-json", File.join(dir, "artifact-list.json"),
    "--out", out
  ]
  records.each { |path| args += ["--verification-record", path] }
  args += extra
  run_candidate(*args)
end

def fake_gh_script(path)
  File.write(path, <<~'RUBY')
    #!/usr/bin/env ruby
        require "digest"
    require "json"
    require "uri"

    state_path = ENV.fetch("FAKE_GH_STATE")
    log_path = ENV["FAKE_GH_LOG"]
    state = JSON.parse(File.read(state_path))
    state["refs"] ||= {}
    state["tag_objects"] ||= {}
    state["releases"] ||= []
    state["assets"] ||= {}
    state["runs"] ||= {}
    state["run_artifacts"] ||= {}

    args = ARGV.dup
    method = "GET"
    input = nil
    headers = []
    api_path = nil
    i = 0
    while i < args.length
      case args[i]
      when "--method"
        method = args[i + 1].to_s.upcase
        i += 2
      when "--input"
        input = args[i + 1]
        i += 2
      when "-H"
        headers << args[i + 1].to_s
        i += 2
      else
        api_path = args[i]
        i += 1
      end
    end
    File.open(log_path, "a") { |f| f.puts("#{method} #{api_path}") } if log_path
    body = nil
    binary_input = nil
    if input
      raw = input == "-" ? STDIN.read : File.binread(input)
      if headers.any? { |h| h.include?("application/octet-stream") } && input != "-"
        binary_input = raw
      else
        body = JSON.parse(raw)
      end
    end
    save_state = lambda do
      File.write(state_path, JSON.pretty_generate(state))
    end
    fail_http = lambda do |code, message|
      $stderr.puts "HTTP #{code}: #{message}"
      exit 1
    end
    not_found = ->(what) { fail_http.call(404, "Not Found (#{what})") }
    parse_repo_path = lambda do |path|
      m = path.match(%r{\Arepos/([^/]+/[^/]+)/(.+)\z})
      not_found.call(path) unless m
      [m[1], m[2]]
    end

    if method == "POST" && api_path.to_s.start_with?("https://" + "uploads.github.com/")
      uri = URI(api_path)
      m = uri.path.match(%r{\A/repos/([^/]+/[^/]+)/releases/(\d+)/assets\z})
      not_found.call(api_path) unless m
      release_id = m[2]
      name = URI.decode_www_form(uri.query.to_s).to_h["name"]
      data = binary_input || "".b
      assets = (state["assets"][release_id] ||= [])
      existing = assets.find { |a| a["name"] == name }
      not_found.call("asset exists") if existing
      id = (state["next_asset_id"] ||= 1000)
      state["next_asset_id"] = id + 1
      asset = {
        "id" => id,
        "name" => name,
        "size" => data.bytesize,
        "digest" => "sha256:" + Digest::SHA256.hexdigest(data),
        "data" => [data].pack("m0")
      }
      assets << asset
      save_state.call
      puts(JSON.generate(asset.reject { |k, _| k == "data" }))
    else
      repository, rest = parse_repo_path.call(api_path.to_s)
      repo_ok = repository == state.fetch("repository", "ttbc-dev/aot_mcp")
      not_found.call(repository) unless repo_ok
      if method == "GET" && (m = rest.match(%r{\Agit/ref/tags/(.+)\z}))
        tag = URI.decode_www_form_component(m[1])
        ref = state["refs"]["tags/#{tag}"]
        not_found.call("tag ref") unless ref
        puts JSON.generate(ref)
      elsif method == "POST" && rest == "git/tags"
        unless body.is_a?(Hash) && body["tag"].is_a?(String) && body["message"].is_a?(String) &&
               body["object"].is_a?(String) && body["object"].match?(/\A[0-9a-f]{40}\z/) &&
               body["type"] == "commit" && body["tagger"].is_a?(Hash)
          fail_http.call(422, "Invalid request (git/tags body shape)")
        end
        sha = Digest::SHA256.hexdigest(JSON.generate(body))[0, 40]
        doc = {
          "sha" => sha, "tag" => body["tag"], "message" => body["message"],
          "object" => { "type" => body["type"], "sha" => body["object"] },
          "tagger" => body["tagger"]
        }
        state["tag_objects"][sha] = doc
        save_state.call
        puts JSON.generate(doc)
      elsif method == "GET" && (m = rest.match(%r{\Agit/tags/([0-9a-f]{40})\z}))
        obj = state["tag_objects"][m[1]]
        not_found.call("tag object") unless obj
        puts JSON.generate(obj)
      elsif method == "POST" && rest == "git/refs"
        ref_name = body["ref"].to_s
        not_found.call("bad ref") unless ref_name.start_with?("refs/tags/")
        tag = ref_name.sub("refs/tags/", "")
        not_found.call("ref exists") if state["refs"]["tags/#{tag}"]
        sha = body["sha"]
        tag_obj = state["tag_objects"][sha]
        ref = { "ref" => ref_name, "object" => { "type" => tag_obj ? "tag" : "commit", "sha" => sha } }
        state["refs"]["tags/#{tag}"] = ref
        save_state.call
        puts JSON.generate(ref)
      elsif method == "GET" && (m = rest.match(%r{\Areleases\?per_page=100(?:&page=(\d+))?\z}))
        page = (m[1] || "1").to_i
        puts JSON.generate(state["releases"].slice((page - 1) * 100, 100) || [])
      elsif method == "POST" && rest == "releases"
        id = (state["next_release_id"] ||= 500)
        state["next_release_id"] = id + 1
        release = {
          "id" => id, "tag_name" => body["tag_name"], "name" => body["name"],
          "body" => body["body"], "draft" => body["draft"],
          "prerelease" => body["prerelease"],
          "html_url" => "https://github.com/#{repository}/releases/tag/#{body['tag_name']}"
        }
        state["releases"] << release
        state["assets"][id.to_s] ||= []
        save_state.call
        puts JSON.generate(release)
      elsif method == "GET" && (m = rest.match(%r{\Areleases/(\d+)/assets\?per_page=100(?:&page=(\d+))?\z}))
        page = (m[2] || "1").to_i
        assets = (state["assets"][m[1]] || []).slice((page - 1) * 100, 100) || []
        puts JSON.generate(assets.map { |a| a.reject { |k, _| k == "data" } })
      elsif method == "GET" && (m = rest.match(%r{\Areleases/assets/(\d+)\z}))
        id = m[1].to_i
        asset = state["assets"].values.flatten.find { |a| a["id"] == id }
        not_found.call("asset") unless asset
        STDOUT.binmode
        STDOUT.write(asset["data"].unpack1("m0"))
      elsif method == "GET" && (m = rest.match(%r{\Aactions/runs/(\d+)\z}))
        run = state["runs"][m[1]]
        not_found.call("run") unless run
        puts JSON.generate(run)
      elsif method == "GET" && (m = rest.match(%r{\Aactions/runs/(\d+)/artifacts\?per_page=100(?:&page=(\d+))?\z}))
        page = (m[2] || "1").to_i
        items = (state["run_artifacts"][m[1]] || []).slice((page - 1) * 100, 100) || []
        puts JSON.generate({ "artifacts" => items })
      else
        fail_http.call(404, "unexpected fake gh request #{method} #{rest}")
      end
    end
  RUBY
  File.chmod(0o755, path)
end

def base_gh_state
  {
    "repository" => ReleaseApproval::REPOSITORY,
    "refs" => {}, "tag_objects" => {}, "releases" => [], "assets" => {},
    "runs" => {}, "run_artifacts" => {}
  }
end

def write_gh_state(path, doc)
  File.write(path, JSON.pretty_generate(doc))
  path
end

def read_gh_state(path)
  JSON.parse(File.read(path))
end

def publish_args(fx, staging, auth, extra = [])
  [
    "publish-draft", "--staging", staging, "--repo", fx[:repo],
    "--version", fx[:version], "--tag", fx[:tag],
    "--source-commit", fx[:commit],
    "--repository", ReleaseApproval::REPOSITORY,
    "--candidate-run-id", "4242",
    "--candidate-artifact-name", "release-candidate-4242-1",
    "--approval-digest", fx[:digest],
    "--authorization", auth,
    "--now", CHECK_TIME,
    *extra
  ]
end

def rubygems_args(fx, staging, auth, extra = [])
  [
    "rubygems-publish", "--staging", staging, "--repo", fx[:repo],
    "--version", fx[:version], "--tag", fx[:tag],
    "--source-commit", fx[:commit],
    "--repository", ReleaseApproval::REPOSITORY,
    "--candidate-run-id", "4242",
    "--candidate-artifact-name", "release-candidate-4242-1",
    "--approval-digest", fx[:digest],
    "--authorization", auth,
    "--now", CHECK_TIME,
    *extra
  ]
end

Dir.mktmpdir("release-candidate-test") do |tmp|
  info = create_fixture(tmp)
  native_staging = stage_native_fixture(tmp, info)
  gem_staging, gem_identity = stage_gem_fixture(tmp, info)
  records = write_verification_records(tmp, info)
  fake_gh = File.join(tmp, "fake-gh")
  fake_gh_script(fake_gh)

  gh_state_path = File.join(tmp, "gh-state.json")
  gh_log_path = File.join(tmp, "gh.log")
  gh_env = { "FAKE_GH_STATE" => gh_state_path, "FAKE_GH_LOG" => gh_log_path }
  write_gh_state(gh_state_path, base_gh_state)
  write_json(File.join(tmp, "artifact-list.json"), {
    "artifacts" => [
      { "id" => 101, "name" => "release-candidate-native-4242-1", "expired" => false,
        "created_at" => "2026-12-30T01:00:00Z", "retention_days" => 14 },
      { "id" => 202, "name" => "release-candidate-gem-4242-1", "expired" => false,
        "created_at" => "2026-12-30T01:00:00Z", "retention_days" => 14 }
    ]
  })

  puts "== candidate preflight (strict main/read-only/conflicts) =="
  validation_out = File.join(tmp, "validation.json")
  out, err, st = run_candidate(
    "validate", "--repo", info[:repo], "--version", info[:version],
    "--tag", info[:tag], "--source-commit", info[:commit], "--mode", "dry-run",
    "--ref", "refs/heads/main", "--event-name", "workflow_dispatch",
    "--github-sha", info[:commit], "--repository", ReleaseApproval::REPOSITORY,
    "--main-ref", "main", "--gh", fake_gh, "--now", CHECK_TIME,
    "--output", validation_out,
    env: gh_env
  )
  validation = File.file?(validation_out) ? JSON.parse(File.read(validation_out)) : {}
  report("candidate preflight accepts exact trusted-main dispatch with unused tag/release",
         st.success? && validation["valid"] == true &&
         validation["publication_eligible"] == true &&
         validation["source_commit"] == info[:commit] &&
         validation["release_notes"]["path"] == "docs/release-notes/#{info[:tag]}.md" &&
         validation["pins"] == info[:pins],
         (err + out).lines.first&.strip)

  out, err, st = run_candidate(
    "validate", "--repo", info[:repo], "--version", info[:version],
    "--tag", info[:tag], "--source-commit", info[:commit], "--mode", "dry-run",
    "--ref", "refs/heads/issue-126-agent", "--event-name", "workflow_dispatch",
    "--github-sha", info[:commit], "--repository", ReleaseApproval::REPOSITORY,
    "--main-ref", "main", "--gh", fake_gh, "--now", CHECK_TIME,
    env: gh_env
  )
  report("candidate preflight rejects untrusted branch ref",
         !st.success? && (out + err).include?("strict dry-run must be dispatched from refs/heads/main"))

  out, err, st = run_candidate(
    "validate", "--repo", info[:repo], "--version", info[:version],
    "--tag", info[:tag], "--source-commit", info[:parent_commit], "--mode", "dry-run",
    "--ref", "refs/heads/main", "--event-name", "workflow_dispatch",
    "--github-sha", info[:parent_commit], "--repository", ReleaseApproval::REPOSITORY,
    "--main-ref", "main", "--gh", fake_gh, "--now", CHECK_TIME,
    env: gh_env
  )
  report("candidate preflight rejects wrong source commit",
         !st.success? && (out + err).include?("mismatched tag/commit"))

  conflict_state = base_gh_state
  conflict_state["refs"]["tags/#{info[:tag]}"] = {
    "ref" => "refs/tags/#{info[:tag]}",
    "object" => { "type" => "commit", "sha" => info[:commit] }
  }
  write_gh_state(File.join(tmp, "gh-conflict-tag.json"), conflict_state)
  out, err, st = run_candidate(
    "validate", "--repo", info[:repo], "--version", info[:version],
    "--tag", info[:tag], "--source-commit", info[:commit], "--mode", "dry-run",
    "--ref", "refs/heads/main", "--event-name", "workflow_dispatch",
    "--github-sha", info[:commit], "--repository", ReleaseApproval::REPOSITORY,
    "--main-ref", "main", "--gh", fake_gh, "--now", CHECK_TIME,
    env: gh_env.merge("FAKE_GH_STATE" => File.join(tmp, "gh-conflict-tag.json"))
  )
  report("candidate preflight rejects existing tag conflict",
         !st.success? && (out + err).include?("already exists on GitHub"))

  release_conflict = base_gh_state
  release_conflict["releases"] << { "id" => 1, "tag_name" => info[:tag], "draft" => true, "name" => "x", "body" => "x" }
  write_gh_state(File.join(tmp, "gh-conflict-release.json"), release_conflict)
  out, err, st = run_candidate(
    "validate", "--repo", info[:repo], "--version", info[:version],
    "--tag", info[:tag], "--source-commit", info[:commit], "--mode", "dry-run",
    "--ref", "refs/heads/main", "--event-name", "workflow_dispatch",
    "--github-sha", info[:commit], "--repository", ReleaseApproval::REPOSITORY,
    "--main-ref", "main", "--gh", fake_gh, "--now", CHECK_TIME,
    env: gh_env.merge("FAKE_GH_STATE" => File.join(tmp, "gh-conflict-release.json"))
  )
  report("candidate preflight rejects existing release conflict",
         !st.success? && (out + err).include?("already exists on GitHub"))

  write_gh_state(gh_state_path, base_gh_state)

  puts "== candidate staging and canonical approval package =="
  out1, err1, st1 = stage_package(tmp, info, native_staging, gem_staging, records, out_name: "candidate-a")
  out2, err2, st2 = stage_package(tmp, info, native_staging, gem_staging, records, out_name: "candidate-b")
  a_dir = File.join(tmp, "candidate-a")
  b_dir = File.join(tmp, "candidate-b")
  pkg_a = File.file?(File.join(a_dir, "approval-package.json")) ? JSON.parse(File.read(File.join(a_dir, "approval-package.json"))) : {}
  pkg_b = File.file?(File.join(b_dir, "approval-package.json")) ? JSON.parse(File.read(File.join(b_dir, "approval-package.json"))) : {}
  report("candidate stage produces verified publication-eligible dual-channel staging + canonical approval digest",
         st1.success? && st2.success? &&
         Dir.children(a_dir).sort == %w[approval-package.json github rubygems verification verification-record.json].sort &&
         pkg_a["schema"] == ReleaseApproval::SCHEMA &&
         pkg_a["repository"] == ReleaseApproval::REPOSITORY &&
         pkg_a["version"] == info[:version] && pkg_a["tag"] == info[:tag] &&
         pkg_a["source_git_commit"] == info[:commit] &&
         pkg_a["publication_eligible"] == true &&
         pkg_a["eligibility_reasons"] == [] &&
         pkg_a["approval_digest"] == ReleaseApproval.compute_digest(pkg_a) &&
         pkg_a["approval_digest"] == pkg_b["approval_digest"] &&
         pkg_a.dig("channels", "github-release", "input_artifact", "id") == "101" &&
         pkg_a.dig("channels", "rubygems", "input_artifact", "id") == "202" &&
         pkg_a.dig("channels", "rubygems", "gem", "sha256") == gem_identity[:sha256] &&
         pkg_a["required_verifications"].all? { |r| r["status"] == "PASS" } &&
         pkg_a["required_verifications"].any? { |r| r["name"] == "m3-readiness" } &&
         pkg_a["required_verifications"].any? { |r| r["name"] == "oracle-4.1.0" } &&
         pkg_a["required_verifications"].any? { |r| r["name"] == "rubygem-install-4.1.0" } &&
         pkg_a["required_verifications"].any? { |r| r["name"] == "license-notice-provenance" } &&
         pkg_a.dig("channels", "github-release", "release_assets").none? { |a| a["name"].start_with?("install-report") || a["kind"] == "install-report" },
         (err1 + out1 + err2 + out2).lines.first&.strip)
  # Same input bytes + fixed recorded_at yields the same canonical digest.
  report("approval digest is deterministic over canonical package content",
         pkg_a["approval_digest"] == pkg_b["approval_digest"] &&
         File.read(File.join(a_dir, "approval-package.json")) == File.read(File.join(b_dir, "approval-package.json")),
         "digests differ")

  # Staging output excludes verification-only material from user archives
  # (already enforced by package/gem manifests); also assert the staged
  # release asset set contains no evidence/install-report paths.
  gh_asset_names = pkg_a.dig("channels", "github-release", "release_assets").map { |a| a["name"] }
  report("staged user release assets exclude verification-only material",
         gh_asset_names.none? { |n| n.include?("evidence") || n.include?("install-report") || n.include?("candidate-manifest") } &&
         !File.exist?(File.join(a_dir, "github", "install-report-3.4.13.json")) &&
         File.exist?(File.join(a_dir, "verification", "cruby-3.4.13.json")))

  digest = pkg_a["approval_digest"]
  auth = ReleaseApproval.github_authorization(info[:tag], info[:commit], digest)
  rg_auth = ReleaseApproval.rubygems_authorization(info[:tag], info[:commit], digest)

  # Candidate override branch rehearsal is staged but never publication eligible.
  # An existing tag pointing at another commit must be tolerated for this
  # dry-run-only rehearsal across candidate build/promotion validation paths.
  git_run(info[:repo], "tag", info[:tag], info[:parent_commit])
  _o, e_tag, s_tag = run_tool(
    File.join(TEST_ROOT, "tools/release_build.rb"),
    "--validate-only", "--repo", info[:repo], "--version", info[:version],
    "--tag", info[:tag], "--source-commit", info[:commit]
  )
  _o2, e_tag2, s_tag2 = run_tool(
    File.join(TEST_ROOT, "tools/release_build.rb"),
    "--validate-only", "--repo", info[:repo], "--version", info[:version],
    "--tag", info[:tag], "--source-commit", info[:commit],
    "--allow-existing-tag-mismatch"
  )
  report("candidate override flag tolerates existing tag mismatch in release_build validation",
         !s_tag.success? && e_tag.include?("existing tag") &&
         s_tag2.success?, (e_tag + e_tag2).lines.first&.strip)

  tag_gem_stage = File.join(tmp, "gem-staging-tag-mismatch")
  tag_gem_args = [
    "stage", "--repo", info[:repo],
    "--gem", File.join(gem_staging, "aot_mcp-#{info[:version]}.gem"),
    "--manifest", File.join(gem_staging, "gem-candidate-manifest.json"),
    "--version", info[:version], "--tag", info[:tag],
    "--source-commit", info[:commit], "--out", tag_gem_stage
  ]
  Dir.glob(File.join(gem_staging, "install-report-*.json")).sort.each do |p|
    tag_gem_args += ["--install-report", p]
  end
  _o, e_gs1, s_gs1 = run_tool(File.join(TEST_ROOT, "tools/gem_release.rb"), *tag_gem_args)
  _o2, e_gs2, s_gs2 = run_tool(File.join(TEST_ROOT, "tools/gem_release.rb"),
                               *tag_gem_args, "--allow-existing-tag-mismatch")
  report("candidate override flag tolerates existing tag mismatch in gem staging",
         !s_gs1.success? && e_gs1.include?("existing tag") &&
         s_gs2.success? && File.directory?(tag_gem_stage),
         (e_gs1 + e_gs2).lines.first&.strip)

  strict_tag_out = File.join(tmp, "candidate-strict-tag-mismatch")
  out, err, st = stage_package(tmp, info, native_staging, gem_staging, records,
                               out_name: "candidate-strict-tag-mismatch")
  report("strict candidate stage rejects existing local tag mismatch without override",
         !st.success? && (out + err).include?("existing tag") &&
         !File.exist?(strict_tag_out), (err + out).lines.first&.strip)

  override_dir = File.join(tmp, "candidate-override")
  out, err, st = stage_package(tmp, info, native_staging, gem_staging, records,
                               out_name: "candidate-override",
                               extra: ["--ref", "refs/heads/issue-126-agent", "--candidate-override"])
  override_pkg = File.file?(File.join(override_dir, "approval-package.json")) ? JSON.parse(File.read(File.join(override_dir, "approval-package.json"))) : {}
  git_run(info[:repo], "tag", "-d", info[:tag])
  report("candidate override rehearsal stages marked publication-ineligible with existing tag mismatch",
         st.success? && override_pkg["publication_eligible"] == false &&
         override_pkg["eligibility_reasons"].include?("candidate-override-dry-run") &&
         override_pkg["eligibility_reasons"].include?("untrusted-ref"),
         (err + out).lines.first&.strip)
  out, err, st = run_candidate(
    "verify-staging", "--staging", override_dir, "--repo", info[:repo],
    "--repository", ReleaseApproval::REPOSITORY,
    "--version", info[:version], "--tag", info[:tag],
    "--source-commit", info[:commit], "--require-publication-eligible",
    "--channel", "github-release", "--now", CHECK_TIME
  )
  report("verify-staging rejects publication-ineligible override package",
         !st.success? && (out + err).include?("not publication eligible"))

  noncanonical_dir = File.join(tmp, "candidate-noncanonical")
  nc_out, nc_err, nc_st = stage_package(
    tmp, info, native_staging, gem_staging, records,
    out_name: "candidate-noncanonical",
    extra: ["--repository", "ttbc-dev/other"]
  )
  nc_pkg_path = File.join(noncanonical_dir, "approval-package.json")
  nc_pkg = File.file?(nc_pkg_path) ? JSON.parse(File.read(nc_pkg_path)) : {}
  forged = JSON.parse(JSON.generate(nc_pkg))
  forged["publication_eligible"] = true
  forged["eligibility_reasons"] = []
  forged["approval_digest"] = ReleaseApproval.compute_digest(forged)
  write_json(nc_pkg_path, forged)
  out, err, st = run_candidate(
    "verify-staging", "--staging", noncanonical_dir, "--repo", info[:repo],
    "--repository", "ttbc-dev/other",
    "--version", info[:version], "--tag", info[:tag],
    "--source-commit", info[:commit], "--require-publication-eligible",
    "--channel", "github-release", "--approval-digest", forged["approval_digest"],
    "--now", CHECK_TIME
  )
  report("verify-staging rejects self-declared eligibility for non-canonical repository",
         nc_st.success? && nc_pkg["publication_eligible"] == false &&
         nc_pkg["eligibility_reasons"].include?("non-canonical-repository") &&
         !st.success? && (out + err).include?("canonical repository"),
         (out + err).lines.first&.strip)

  out, err, st = run_candidate(
    "verify-staging", "--staging", a_dir, "--repo", info[:repo],
    "--repository", ReleaseApproval::REPOSITORY,
    "--version", info[:version], "--tag", info[:tag],
    "--source-commit", info[:commit], "--require-publication-eligible",
    "--channel", "github-release",
    "--candidate-run-id", "4242",
    "--candidate-artifact-name", "release-candidate-4242-1",
    "--approval-digest", digest, "--now", CHECK_TIME
  )
  report("verify-staging accepts exact publication-eligible package, digest and channel",
         st.success? && out.include?("approval_digest=#{digest}"), (err + out).lines.first&.strip)

  # Explicit missing-record invocation (drop oracle record).
  missing_out = File.join(tmp, "candidate-missing-oracle")
  args = [
    "stage", "--repo", info[:repo], "--version", info[:version],
    "--tag", info[:tag], "--source-commit", info[:commit],
    "--repository", ReleaseApproval::REPOSITORY,
    "--run-id", "4242", "--run-attempt", "1",
    "--ref", "refs/heads/main", "--event-name", "workflow_dispatch",
    "--github-sha", info[:commit], "--recorded-at", SEED_TIME, "--now", CHECK_TIME,
    "--native-staging", native_staging, "--gem-staging", gem_staging,
    "--artifact-id", "native=101", "--artifact-id", "gem=202",
    "--artifact-list-json", File.join(tmp, "artifact-list.json"), "--out", missing_out
  ]
  (records - [records.find { |p| File.basename(p).start_with?("oracle-") }]).each do |p|
    args += ["--verification-record", p]
  end
  out, err, st = run_candidate(*args)
  report("candidate stage rejects missing required verification record and leaves no staging",
         !st.success? && (out + err).include?("missing required verification record") &&
         !File.exist?(missing_out), (err + out).lines.first&.strip)

  failed_records = records.dup
  bad_root = File.join(tmp, "bad-records")
  FileUtils.mkdir_p(bad_root)
  failed_list = records.map do |p|
    doc = JSON.parse(File.read(p))
    if doc["kind"] == "frozen-string-literal-oracle"
      doc["status"] = "FAIL"
    end
    dest = File.join(bad_root, File.basename(p))
    write_json(dest, doc)
    dest
  end
  out, err, st = stage_package(tmp, info, native_staging, gem_staging, failed_list, out_name: "candidate-failed-record")
  report("candidate stage rejects failed verification record",
         !st.success? && (out + err).include?("status \"FAIL\" != PASS"),
         (err + out).lines.first&.strip)

  expired_list = write_json(File.join(tmp, "artifact-list-expired.json"), {
    "artifacts" => [
      { "id" => 101, "name" => "release-candidate-native-4242-1", "expired" => true,
        "created_at" => "2026-12-30T01:00:00Z", "retention_days" => 14 },
      { "id" => 202, "name" => "release-candidate-gem-4242-1", "expired" => false,
        "created_at" => "2026-12-30T01:00:00Z", "retention_days" => 14 }
    ]
  })
  out, err, st = stage_package(tmp, info, native_staging, gem_staging, records,
                               out_name: "candidate-expired-artifact",
                               extra: ["--artifact-list-json", expired_list])
  report("candidate stage rejects expired input artifact identity",
         !st.success? && (out + err).include?("is expired"),
         (err + out).lines.first&.strip)

  stale_list = write_json(File.join(tmp, "artifact-list-stale.json"), {
    "artifacts" => [
      { "id" => 101, "name" => "release-candidate-native-4242-1", "expired" => false,
        "created_at" => "2026-01-01T00:00:00Z", "retention_days" => 14 },
      { "id" => 202, "name" => "release-candidate-gem-4242-1", "expired" => false,
        "created_at" => "2026-12-30T01:00:00Z", "retention_days" => 14 }
    ]
  })
  out, err, st = stage_package(tmp, info, native_staging, gem_staging, records,
                               out_name: "candidate-stale-artifact",
                               extra: ["--artifact-list-json", stale_list])
  report("candidate stage rejects stale input artifact created_at",
         !st.success? && (out + err).include?("stale/future-dated"),
         (err + out).lines.first&.strip)

  tampered_gem_staging = File.join(tmp, "gem-staging-tampered")
  FileUtils.cp_r(gem_staging, tampered_gem_staging)
  File.open(File.join(tampered_gem_staging, "aot_mcp-#{info[:version]}.gem"), "r+b") do |f|
    f.seek(100); f.write("X")
  end
  out, err, st = stage_package(tmp, info, native_staging, tampered_gem_staging, records, out_name: "candidate-bad-gem")
  report("candidate stage rejects tampered gem staging bytes",
         !st.success? && (out + err).include?("digest"), (err + out).lines.first&.strip)

  # A clean commit not reachable from trusted main cannot be staged as a
  # publication-eligible candidate.
  git_run(info[:repo], "checkout", "-q", "-b", "untrusted-side", info[:commit])
  File.write(File.join(info[:repo], "README.md"), File.read(File.join(info[:repo], "README.md")) + "\nside\n")
  git_run(info[:repo], "add", "-A")
  git_run(info[:repo], "commit", "-q", "-m", "side commit not on main")
  side_commit = git_run(info[:repo], "rev-parse", "HEAD")[0].strip
  side_info = info.merge(commit: side_commit)
  out, err, st = stage_package(tmp, side_info, native_staging, gem_staging, records,
                               out_name: "candidate-side-commit")
  git_run(info[:repo], "checkout", "-q", "main")
  report("candidate stage rejects source commit not reachable from trusted main",
         !st.success? && (out + err).include?("not an ancestor of trusted"),
         (err + out).lines.first&.strip)
  report("rejected non-ancestor candidate leaves no staging",
         !File.exist?(File.join(tmp, "candidate-side-commit")))

  puts "== package validation negative controls =="
  verify_base = [
    "verify-staging", "--repo", info[:repo],
    "--repository", ReleaseApproval::REPOSITORY,
    "--version", info[:version], "--tag", info[:tag],
    "--source-commit", info[:commit], "--channel", "github-release"
  ]
  expect_verify_fail = lambda do |label, staging, extra = []|
    o, e, s = run_candidate(*(verify_base + ["--staging", staging, *extra]))
    report("verify-staging rejects #{label}", !s.success?, (e + o).lines.first&.strip)
    e + o
  end
  expect_verify_fail.call("wrong approval digest", a_dir, ["--approval-digest", "0" * 64])
  expect_verify_fail.call("wrong source commit", a_dir, ["--source-commit", info[:parent_commit]])
  expect_verify_fail.call("wrong tag", a_dir, ["--tag", "v9.9.9"])
  expect_verify_fail.call("wrong repository binding", a_dir, ["--repository", "ttbc-dev/other"])
  expect_verify_fail.call("expired package", a_dir, ["--now", EXPIRED_TIME])
  expect_verify_fail.call("wrong run id", a_dir, ["--candidate-run-id", "9999"])
  expect_verify_fail.call("wrong artifact name", a_dir, ["--candidate-artifact-name", "release-candidate-4242-2"])

  altered_pkg_dir = File.join(tmp, "altered-pkg")
  FileUtils.cp_r(a_dir, altered_pkg_dir)
  altered_path = File.join(altered_pkg_dir, "approval-package.json")
  altered_doc = JSON.parse(File.read(altered_path))
  altered_doc["publication_eligible"] = false
  write_json(altered_path, altered_doc)
  expect_verify_fail.call("altered package without matching digest", altered_pkg_dir)

  altered_asset_dir = File.join(tmp, "altered-asset")
  FileUtils.cp_r(a_dir, altered_asset_dir)
  asset_name = pkg_a.dig("channels", "github-release", "release_assets").find { |a| a["kind"] == "archive" }["name"]
  File.open(File.join(altered_asset_dir, "github", asset_name), "ab") { |f| f.write("tamper\n") }
  expect_verify_fail.call("altered staged asset bytes", altered_asset_dir)

  missing_evidence_dir = File.join(tmp, "missing-evidence")
  FileUtils.cp_r(a_dir, missing_evidence_dir)
  FileUtils.rm_f(File.join(missing_evidence_dir, "verification", "oracle-4.1.0.json"))
  text = expect_verify_fail.call("missing verification evidence file", missing_evidence_dir)
  report("missing verification evidence failure names the absent evidence",
         text.include?("oracle-4.1.0.json") || text.include?("verification evidence") || text.include?("required verification evidence"),
         text.lines.first&.strip)

  nested_extra_dir = File.join(tmp, "nested-extra")
  FileUtils.cp_r(a_dir, nested_extra_dir)
  FileUtils.mkdir_p(File.join(nested_extra_dir, "github", "sub"))
  FileUtils.cp(File.join(nested_extra_dir, "github", "SHA256SUMS"),
               File.join(nested_extra_dir, "github", "sub", "SHA256SUMS"))
  expect_verify_fail.call("extra nested file duplicating an asset basename", nested_extra_dir)

  missing_verif_dir = File.join(tmp, "missing-verification-entry")
  FileUtils.cp_r(a_dir, missing_verif_dir)
  mv_path = File.join(missing_verif_dir, "approval-package.json")
  mv_doc = JSON.parse(File.read(mv_path))
  mv_doc["required_verifications"].reject! { |r| r["name"].start_with?("cruby-") }
  mv_doc["approval_digest"] = ReleaseApproval.compute_digest(mv_doc)
  write_json(mv_path, mv_doc)
  o, e, s = run_candidate(
    *(verify_base + ["--staging", missing_verif_dir, "--require-publication-eligible",
                    "--approval-digest", mv_doc["approval_digest"], "--now", CHECK_TIME])
  )
  report("verify-staging rejects digest-valid package with incomplete mandatory verifications",
         !s.success? && (o + e).include?("missing mandatory verification"),
         (e + o).lines.first&.strip)

  o, e, s = run_candidate(
    "verify-release", "--staging", a_dir,
    "--repository", ReleaseApproval::REPOSITORY,
    "--version", info[:version], "--tag", info[:tag],
    "--source-commit", info[:commit], "--expect", "draft",
    "--download-dir", File.join(tmp, "draft-download"),
    "--gh", fake_gh, "--now", CHECK_TIME
  )
  report("verify-release requires --repo source binding", !s.success? && (o + e).include?("--repo"),
         (e + o).lines.first&.strip)

  wrong_channel = run_candidate(
    "verify-staging", "--staging", a_dir, "--repo", info[:repo],
    "--repository", ReleaseApproval::REPOSITORY,
    "--version", info[:version], "--tag", info[:tag],
    "--source-commit", info[:commit], "--channel", "rubygems",
    "--authorization", auth, "--now", CHECK_TIME
  )
  report("verify-staging rejects authorization for the wrong channel/action",
         !wrong_channel[2].success? && (wrong_channel[0] + wrong_channel[1]).include?("authorization mismatch"))

  puts "== promotion preflight and separate GitHub draft workflow controls =="
  promotion_state = base_gh_state
  promotion_state["runs"]["4242"] = {
    "path" => ".github/workflows/release-candidate.yml",
    "event" => "workflow_dispatch", "status" => "completed", "conclusion" => "success",
    "head_sha" => info[:commit], "head_branch" => "main",
    "created_at" => "2026-12-30T01:00:00Z"
  }
  promotion_state["run_artifacts"]["4242"] = [{
    "id" => 777, "name" => "release-candidate-4242-1", "expired" => false,
    "created_at" => "2026-12-30T01:00:00Z", "retention_days" => 14
  }]
  write_gh_state(File.join(tmp, "gh-promotion.json"), promotion_state)
  promo_env = { "FAKE_GH_STATE" => File.join(tmp, "gh-promotion.json"), "FAKE_GH_LOG" => gh_log_path }
  validate_promo_args = [
    "validate-promotion", "--repo", info[:repo], "--version", info[:version],
    "--tag", info[:tag], "--source-commit", info[:commit], "--mode", "release-draft",
    "--channel", "github-release", "--candidate-run-id", "4242",
    "--candidate-artifact-name", "release-candidate-4242-1",
    "--approval-digest", digest, "--authorization", auth,
    "--ref", "refs/heads/main", "--event-name", "workflow_dispatch",
    "--github-sha", info[:commit], "--repository", ReleaseApproval::REPOSITORY,
    "--main-ref", "main", "--gh", fake_gh, "--now", CHECK_TIME
  ]
  out, err, st = run_candidate(*validate_promo_args, env: promo_env)
  report("promotion preflight accepts successful main candidate run/artifact and exact authorization",
         st.success? && out.include?("artifact_id=777"), (err + out).lines.first&.strip)

  promo_bad = [
    ["wrong authorization", "--authorization",
     "authorize-release-draft #{info[:tag]} #{info[:commit]} #{'0' * 64}"],
    ["untrusted ref", "--ref", "refs/heads/issue-126-agent"],
    ["wrong candidate run", "--candidate-run-id", "9999"],
    ["wrong candidate artifact name", "--candidate-artifact-name", "release-candidate-4242-2"]
  ]
  promo_bad.each do |label, flag, value|
    args = validate_promo_args.dup
    args[args.index(flag) + 1] = value
    o, e, s = run_candidate(*args, env: promo_env)
    report("promotion preflight rejects #{label}", !s.success?, (e + o).lines.first&.strip)
  end

  # Candidate run/artifact negative states.
  promo_negatives = {
    "untrusted candidate branch" => lambda { |d| d["runs"]["4242"]["head_branch"] = "feature" },
    "failed candidate run" => lambda { |d| d["runs"]["4242"]["conclusion"] = "failure" },
    "candidate run wrong workflow" => lambda { |d| d["runs"]["4242"]["path"] = ".github/workflows/other.yml" },
    "candidate run wrong source" => lambda { |d| d["runs"]["4242"]["head_sha"] = info[:parent_commit] },
    "expired candidate artifact" => lambda { |d| d["run_artifacts"]["4242"][0]["expired"] = true },
    "stale candidate run" => lambda { |d| d["runs"]["4242"]["created_at"] = "2026-01-01T00:00:00Z" }
  }
  promo_negatives.each do |label, mutate|
    state = JSON.parse(JSON.generate(promotion_state))
    mutate.call(state)
    path = File.join(tmp, "gh-neg-#{label.tr(' ', '-')}.json")
    write_gh_state(path, state)
    o, e, s = run_candidate(*validate_promo_args,
                            env: promo_env.merge("FAKE_GH_STATE" => path))
    report("promotion preflight rejects #{label}", !s.success?, (e + o).lines.first&.strip)
  end

  rg_promo_state = JSON.parse(JSON.generate(promotion_state))
  rg_promo_state["tag_objects"]["d" * 40] = {
    "sha" => "d" * 40, "tag" => info[:tag], "message" => "x",
    "object" => { "type" => "commit", "sha" => info[:commit] }
  }
  rg_promo_state["refs"]["tags/#{info[:tag]}"] = {
    "ref" => "refs/tags/#{info[:tag]}",
    "object" => { "type" => "tag", "sha" => "d" * 40 }
  }
  rg_promo_state["releases"] << {
    "id" => 620, "tag_name" => info[:tag], "name" => "aot_mcp #{info[:tag]}",
    "body" => File.read(File.join(a_dir, "github", "RELEASE_NOTES.md")),
    "draft" => false, "prerelease" => false,
    "html_url" => "https://github.com/ttbc-dev/aot_mcp/releases/tag/#{info[:tag]}"
  }
  rg_promo_path = File.join(tmp, "gh-promotion-rubygems.json")
  write_gh_state(rg_promo_path, rg_promo_state)
  rg_promo_env = promo_env.merge("FAKE_GH_STATE" => rg_promo_path)
  out, err, st = run_candidate(
    "validate-promotion", "--repo", info[:repo], "--version", info[:version],
    "--tag", info[:tag], "--source-commit", info[:commit], "--mode", "rubygems-publish",
    "--channel", "rubygems", "--candidate-run-id", "4242",
    "--candidate-artifact-name", "release-candidate-4242-1",
    "--approval-digest", digest, "--authorization", rg_auth,
    "--ref", "refs/heads/main", "--event-name", "workflow_dispatch",
    "--github-sha", info[:commit], "--repository", ReleaseApproval::REPOSITORY,
    "--main-ref", "main", "--gh", fake_gh, "--now", CHECK_TIME,
    env: rg_promo_env
  )
  report("RubyGems promotion preflight accepts exact channel authorization/digest after GitHub publication",
         st.success? && out.include?("promotion preflight rubygems"), (err + out).lines.first&.strip)

  draft_only_state = JSON.parse(JSON.generate(rg_promo_state))
  draft_only_state["releases"].last["draft"] = true
  draft_only_path = write_gh_state(File.join(tmp, "gh-promotion-rubygems-draft.json"), draft_only_state)
  o, e, s = run_candidate(
    "validate-promotion", "--repo", info[:repo], "--version", info[:version],
    "--tag", info[:tag], "--source-commit", info[:commit], "--mode", "rubygems-publish",
    "--channel", "rubygems", "--candidate-run-id", "4242",
    "--candidate-artifact-name", "release-candidate-4242-1",
    "--approval-digest", digest, "--authorization", rg_auth,
    "--ref", "refs/heads/main", "--event-name", "workflow_dispatch",
    "--github-sha", info[:commit], "--repository", ReleaseApproval::REPOSITORY,
    "--main-ref", "main", "--gh", fake_gh, "--now", CHECK_TIME,
    env: promo_env.merge("FAKE_GH_STATE" => draft_only_path)
  )
  report("RubyGems promotion preflight rejects GitHub draft release before final disposition",
         !s.success? && (o + e).include?("still a draft"), (e + o).lines.first&.strip)

  out, err, st = run_candidate(
    "validate-promotion", "--repo", info[:repo], "--version", info[:version],
    "--tag", info[:tag], "--source-commit", info[:commit], "--mode", "rubygems-publish",
    "--channel", "rubygems", "--candidate-run-id", "4242",
    "--candidate-artifact-name", "release-candidate-4242-1",
    "--approval-digest", digest, "--authorization", auth,
    "--ref", "refs/heads/main", "--event-name", "workflow_dispatch",
    "--github-sha", info[:commit], "--repository", ReleaseApproval::REPOSITORY,
    "--main-ref", "main", "--gh", fake_gh, "--now", CHECK_TIME,
    env: promo_env
  )
  report("promotion preflight rejects authorization bound to the other channel",
         !st.success? && (out + err).include?("authorization mismatch"))

  puts "== GitHub draft promotion, safe retry and conflicts =="
  draft_state_path = File.join(tmp, "gh-draft.json")
  write_gh_state(draft_state_path, base_gh_state)
  FileUtils.rm_f(gh_log_path)
  draft_env = { "FAKE_GH_STATE" => draft_state_path, "FAKE_GH_LOG" => gh_log_path }
  FileUtils.rm_f(gh_log_path)
  wrong_auth = "authorize-release-draft #{info[:tag]} #{info[:commit]} #{'0' * 64}"
  out, err, st = run_candidate(
    *publish_args({ repo: info[:repo], version: info[:version], tag: info[:tag],
                    commit: info[:commit], digest: digest },
                  a_dir, wrong_auth, ["--execute", "--gh", fake_gh]),
    env: draft_env
  )
  log_text = File.file?(gh_log_path) ? File.read(gh_log_path) : ""
  report("GitHub promotion rejects wrong authorization with no GitHub call/write",
         !st.success? && (out + err).include?("authorization mismatch") && log_text.empty?,
         (err + out).lines.first&.strip)

  FileUtils.rm_f(gh_log_path)
  wrong_digest_args = publish_args({ repo: info[:repo], version: info[:version], tag: info[:tag],
                                     commit: info[:commit], digest: "0" * 64 },
                                   a_dir, auth, ["--execute", "--gh", fake_gh])
  out, err, st = run_candidate(*wrong_digest_args, env: draft_env)
  log_after_digest = File.file?(gh_log_path) ? File.read(gh_log_path) : ""
  report("GitHub promotion rejects wrong approval digest/run/artifact before any write",
         !st.success? && (out + err).include?("approval digest") && !log_after_digest.match?(/POST/),
         (err + out).lines.first&.strip)
  FileUtils.rm_f(gh_log_path)

  tampered_pub_dir = File.join(tmp, "tampered-publish-staging")
  FileUtils.cp_r(a_dir, tampered_pub_dir)
  File.open(File.join(tampered_pub_dir, "github", asset_name), "ab") { |f| f.write("tamper") }
  out, err, st = run_candidate(
    *publish_args({ repo: info[:repo], version: info[:version], tag: info[:tag],
                    commit: info[:commit], digest: digest },
                  tampered_pub_dir, auth, ["--execute", "--gh", fake_gh]),
    env: draft_env
  )
  log_after_tamper = File.file?(gh_log_path) ? File.read(gh_log_path) : ""
  report("GitHub promotion rejects altered staged asset before any write",
         !st.success? && !log_after_tamper.match?(/POST/),
         (err + out).lines.first&.strip)

  FileUtils.rm_f(gh_log_path)
  result_path = File.join(tmp, "draft-result.json")
  out, err, st = run_candidate(
    *publish_args({ repo: info[:repo], version: info[:version], tag: info[:tag],
                    commit: info[:commit], digest: digest },
                  a_dir, auth, ["--execute", "--gh", fake_gh, "--output", result_path]),
    env: draft_env
  )
  draft_result = File.file?(result_path) ? JSON.parse(File.read(result_path)) : {}
  state = read_gh_state(draft_state_path)
  tag_ref = state["refs"]["tags/#{info[:tag]}"]
  tag_obj = tag_ref ? state["tag_objects"][tag_ref.dig("object", "sha")] : nil
  release = state["releases"].first
  assets = state["assets"][release["id"].to_s] || []
  expected_asset_names = pkg_a.dig("channels", "github-release", "release_assets").map { |a| a["name"] }.sort
  report("GitHub promotion creates annotated tag and DRAFT release only from exact approved bytes",
         st.success? &&
         draft_result["result"] == "PASS" &&
         draft_result["release_draft"] == true && draft_result["final_published"] == false &&
         draft_result["downloaded_bytes_verified"] == true &&
         draft_result["tag_action"] == "created" && draft_result["release_action"] == "created" &&
         tag_ref.dig("object", "type") == "tag" &&
         tag_obj && tag_obj["tag"] == info[:tag] &&
         tag_obj.dig("object", "type") == "commit" && tag_obj.dig("object", "sha") == info[:commit] &&
         release["draft"] == true && release["name"] == "aot_mcp #{info[:tag]}" &&
         release["body"] == File.read(File.join(a_dir, "github", "RELEASE_NOTES.md")) &&
         assets.map { |a| a["name"] }.sort == expected_asset_names &&
         assets.all? { |a| a["digest"] == "sha256:#{pkg_a.dig('channels', 'github-release', 'release_assets').find { |x| x['name'] == a['name'] }['sha256']}" } &&
         !assets.any? { |a| a["name"].include?("evidence") || a["name"].include?("install-report") },
         (err + out).lines.first&.strip)

  FileUtils.rm_f(gh_log_path)
  out, err, st = run_candidate(
    *publish_args({ repo: info[:repo], version: info[:version], tag: info[:tag],
                    commit: info[:commit], digest: digest },
                  a_dir, auth, ["--execute", "--gh", fake_gh]),
    env: draft_env
  )
  log_text = File.file?(gh_log_path) ? File.read(gh_log_path) : ""
  state_after_retry = read_gh_state(draft_state_path)
  report("GitHub promotion safe retry reuses matching tag/draft and uploads no duplicate assets",
         st.success? && out.include?("tag_action=reused") && out.include?("release_action=resumed") &&
         state_after_retry["releases"].size == 1 &&
         !log_text.match?(/POST https:\/\/uploads\.github\.com/),
         (err + out).lines.first&.strip)

  # verify-release: draft state passes with downloaded exact assets; published expectation fails.
  download_dir = File.join(tmp, "draft-download")
  FileUtils.mkdir_p(download_dir)
  pkg_a.dig("channels", "github-release", "release_assets").each do |asset|
    FileUtils.cp(File.join(a_dir, asset["path"]), File.join(download_dir, asset["name"]))
  end
  verify_release_base = [
    "verify-release", "--staging", a_dir, "--repo", info[:repo],
    "--repository", ReleaseApproval::REPOSITORY,
    "--version", info[:version], "--tag", info[:tag],
    "--source-commit", info[:commit], "--download-dir", download_dir,
    "--gh", fake_gh, "--now", CHECK_TIME
  ]
  out, err, st = run_candidate(*verify_release_base, "--expect", "draft", env: draft_env)
  report("verify-release accepts matching draft tag/release notes/assets/downloaded bytes",
         st.success? && out.include?("verified draft release"), (err + out).lines.first&.strip)
  out, err, st = run_candidate(*verify_release_base, "--expect", "published", env: draft_env)
  report("verify-release rejects mismatched draft/published state",
         !st.success? && (out + err).include?("draft state"), (err + out).lines.first&.strip)
  bad_download = File.join(tmp, "bad-download")
  FileUtils.cp_r(download_dir, bad_download)
  File.open(File.join(bad_download, asset_name), "ab") { |f| f.write("x") }
  out, err, st = run_candidate(
    "verify-release", "--staging", a_dir, "--repo", info[:repo],
    "--repository", ReleaseApproval::REPOSITORY,
    "--version", info[:version], "--tag", info[:tag],
    "--source-commit", info[:commit], "--download-dir", bad_download,
    "--expect", "draft", "--gh", fake_gh, "--now", CHECK_TIME, env: draft_env
  )
  report("verify-release rejects altered downloaded asset bytes",
         !st.success?, (err + out).lines.first&.strip)

  # Conflict/refusal controls with existing tags/releases. Each refusal must
  # not mutate tag/release state.
  conflict_dir = File.join(tmp, "conflict-cases")
  FileUtils.mkdir_p(conflict_dir)
  light_state = base_gh_state
  light_state["refs"]["tags/#{info[:tag]}"] = {
    "ref" => "refs/tags/#{info[:tag]}",
    "object" => { "type" => "commit", "sha" => info[:commit] }
  }
  wrong_tag_state = base_gh_state
  wrong_tag_state["tag_objects"]["b" * 40] = {
    "sha" => "b" * 40, "tag" => info[:tag], "message" => "x",
    "object" => { "type" => "commit", "sha" => info[:parent_commit] }
  }
  wrong_tag_state["refs"]["tags/#{info[:tag]}"] = {
    "ref" => "refs/tags/#{info[:tag]}",
    "object" => { "type" => "tag", "sha" => "b" * 40 }
  }
  published_state = JSON.parse(JSON.generate(base_gh_state))
  published_state["tag_objects"]["c" * 40] = {
    "sha" => "c" * 40, "tag" => info[:tag], "message" => "x",
    "object" => { "type" => "commit", "sha" => info[:commit] }
  }
  published_state["refs"]["tags/#{info[:tag]}"] = {
    "ref" => "refs/tags/#{info[:tag]}",
    "object" => { "type" => "tag", "sha" => "c" * 40 }
  }
  published_state["releases"] << {
    "id" => 610, "tag_name" => info[:tag], "name" => "aot_mcp #{info[:tag]}",
    "body" => File.read(File.join(a_dir, "github", "RELEASE_NOTES.md")),
    "draft" => false, "prerelease" => false,
    "html_url" => "https://github.com/ttbc-dev/aot_mcp/releases/tag/#{info[:tag]}"
  }
  published_state["assets"]["610"] = []
  draft_mismatch_state = JSON.parse(JSON.generate(base_gh_state))
  draft_mismatch_state["tag_objects"]["c" * 40] = published_state["tag_objects"]["c" * 40]
  draft_mismatch_state["refs"]["tags/#{info[:tag]}"] = published_state["refs"]["tags/#{info[:tag]}"]
  draft_mismatch_state["releases"] << {
    "id" => 611, "tag_name" => info[:tag], "name" => "aot_mcp #{info[:tag]}",
    "body" => "different notes", "draft" => true, "prerelease" => false,
    "html_url" => "https://github.com/ttbc-dev/aot_mcp/releases/tag/#{info[:tag]}"
  }
  draft_mismatch_state["assets"]["611"] = []

  conflict_states = {
    "lightweight existing tag" => light_state,
    "tag targeting another commit" => wrong_tag_state,
    "published existing release" => published_state,
    "draft with mismatched notes" => draft_mismatch_state
  }
  conflict_states.each do |label, doc|
    path = File.join(conflict_dir, "#{label.tr(' ', '-')}.json")
    write_gh_state(path, doc)
    log = File.join(conflict_dir, "#{label.tr(' ', '-')}.log")
    o, e, s = run_candidate(
      *publish_args({ repo: info[:repo], version: info[:version], tag: info[:tag],
                      commit: info[:commit], digest: digest },
                    a_dir, auth, ["--execute", "--gh", fake_gh]),
      env: { "FAKE_GH_STATE" => path, "FAKE_GH_LOG" => log }
    )
    calls = File.file?(log) ? File.read(log) : ""
    state_after = read_gh_state(path)
    report("GitHub promotion refuses #{label} without mutating state",
           !s.success? && !calls.match?(/POST/) &&
           state_after["releases"].size == doc["releases"].size &&
           state_after["refs"].size == doc["refs"].size &&
           state_after["tag_objects"].size == doc["tag_objects"].size,
           (e + o).lines.first&.strip)
  end

  puts "== RubyGems publication controls =="
  rg_state_path = File.join(tmp, "gh-rubygems.json")
  published_doc = JSON.parse(JSON.generate(state))
  published_doc["releases"].first["draft"] = false
  write_gh_state(rg_state_path, published_doc)
  rg_env = { "FAKE_GH_STATE" => rg_state_path, "FAKE_GH_LOG" => gh_log_path }

  fake_gem = File.join(tmp, "fake-gem.rb")
  gem_log = File.join(tmp, "fake-gem.log")
  File.write(fake_gem, <<~'RUBY')
    #!/usr/bin/env ruby
    File.open(ENV.fetch("FAKE_GEM_LOG"), "a") do |f|
      f.puts(ARGV.join("\n"))
      f.puts("token=#{ENV['GEM_HOST_API_KEY']}")
    end
    if ENV["FAKE_GEM_FAIL"] == "1"
      warn "simulated push failure token=#{ENV['GEM_HOST_API_KEY']}"
      exit 1
    end
    puts "fake gem push ok"
  RUBY
  File.chmod(0o755, fake_gem)
  versions_path = File.join(tmp, "rubygems-versions.json")
  write_json(versions_path, [])

  draft_only_path = File.join(tmp, "gh-rubygems-draft.json")
  write_gh_state(draft_only_path, state)
  out, err, st = run_candidate(
    *rubygems_args({ repo: info[:repo], version: info[:version], tag: info[:tag],
                     commit: info[:commit], digest: digest },
                   a_dir, rg_auth,
                   ["--execute", "--gh", fake_gh, "--gem-bin", fake_gem,
                    "--rubygems-versions-json", versions_path]),
    env: { "FAKE_GH_STATE" => draft_only_path, "FAKE_GH_LOG" => gh_log_path,
           "FAKE_GEM_LOG" => gem_log, "GEM_HOST_API_KEY" => "secret-do-not-log" }
  )
  report("RubyGems promotion refuses while GitHub release is still a draft and pushes nothing",
         !st.success? && (out + err).include?("still a draft") && !File.exist?(gem_log),
         (err + out).lines.first&.strip)

  out, err, st = run_candidate(
    *rubygems_args({ repo: info[:repo], version: info[:version], tag: info[:tag],
                     commit: info[:commit], digest: digest },
                   a_dir, auth,
                   ["--execute", "--gh", fake_gh, "--gem-bin", fake_gem,
                    "--rubygems-versions-json", versions_path]),
    env: rg_env.merge("FAKE_GEM_LOG" => gem_log, "GEM_HOST_API_KEY" => "secret-do-not-log")
  )
  report("RubyGems promotion rejects GitHub-channel authorization before any push",
         !st.success? && (out + err).include?("authorization mismatch") && !File.exist?(gem_log),
         (err + out).lines.first&.strip)

  secret = "super-secret-token-value-do-not-log"
  out, err, st = run_candidate(
    *rubygems_args({ repo: info[:repo], version: info[:version], tag: info[:tag],
                     commit: info[:commit], digest: digest },
                   a_dir, rg_auth,
                   ["--execute", "--gh", fake_gh, "--gem-bin", fake_gem,
                    "--rubygems-versions-json", versions_path]),
    env: rg_env.merge("FAKE_GEM_LOG" => gem_log, "GEM_HOST_API_KEY" => secret)
  )
  gem_log_text = File.file?(gem_log) ? File.read(gem_log) : ""
  report("RubyGems promotion pushes exact approved staged gem via OIDC-compatible path and redacts token",
         st.success? && out.include?("pushed") &&
         gem_log_text.lines.map(&:chomp)[0, 4] ==
           ["push", "--host", "https://rubygems.org",
            File.join(a_dir, "rubygems", "aot_mcp-#{info[:version]}.gem")] &&
         gem_log_text.include?("token=#{secret}") &&
         !out.include?(secret) && !err.include?(secret) &&
         sha256_file(File.join(a_dir, "rubygems", "aot_mcp-#{info[:version]}.gem")) == gem_identity[:sha256],
         (err + out).lines.first&.strip)

  FileUtils.rm_f(gem_log)
  # Already-published exact bytes from a matching snapshot must not re-push.
  write_json(versions_path, [{ "number" => info[:version], "sha" => gem_identity[:sha256] }])
  out, err, st = run_candidate(
    *rubygems_args({ repo: info[:repo], version: info[:version], tag: info[:tag],
                     commit: info[:commit], digest: digest },
                   a_dir, rg_auth,
                   ["--execute", "--gh", fake_gh, "--gem-bin", fake_gem,
                    "--rubygems-versions-json", versions_path]),
    env: rg_env.merge("FAKE_GEM_LOG" => gem_log, "GEM_HOST_API_KEY" => secret)
  )
  report("RubyGems promotion stops without republishing when exact version/bytes already exist",
         st.success? && out.include?("already-published-exact") && !File.exist?(gem_log),
         (err + out).lines.first&.strip)

  write_json(versions_path, [{ "number" => info[:version], "sha" => "f" * 64 }])
  out, err, st = run_candidate(
    *rubygems_args({ repo: info[:repo], version: info[:version], tag: info[:tag],
                     commit: info[:commit], digest: digest },
                   a_dir, rg_auth,
                   ["--execute", "--gh", fake_gh, "--gem-bin", fake_gem,
                    "--rubygems-versions-json", versions_path]),
    env: rg_env.merge("FAKE_GEM_LOG" => gem_log, "GEM_HOST_API_KEY" => secret)
  )
  report("RubyGems promotion stops on already-published conflicting bytes without yank/overwrite",
         !st.success? && (out + err).include?("already exists") && !File.exist?(gem_log),
         (err + out).lines.first&.strip)

  write_json(versions_path, [])
  no_creds_home = File.join(tmp, "no-creds-home")
  FileUtils.mkdir_p(no_creds_home)
  out, err, st = run_candidate(
    *rubygems_args({ repo: info[:repo], version: info[:version], tag: info[:tag],
                     commit: info[:commit], digest: digest },
                   a_dir, rg_auth,
                   ["--execute", "--gh", fake_gh, "--gem-bin", fake_gem,
                    "--rubygems-versions-json", versions_path]),
    env: rg_env.merge("HOME" => no_creds_home, "FAKE_GEM_LOG" => gem_log,
                      "GEM_HOST_API_KEY" => nil, "RUBYGEMS_API_KEY" => nil)
  )
  report("RubyGems promotion fails closed without configured short-lived credentials and pushes nothing",
         !st.success? && (out + err).include?("credentials not configured") && !File.exist?(gem_log),
         (err + out).lines.first&.strip)

  out, err, st = run_candidate(
    *rubygems_args({ repo: info[:repo], version: info[:version], tag: info[:tag],
                     commit: info[:commit], digest: digest },
                   a_dir, rg_auth,
                   ["--execute", "--gh", fake_gh, "--gem-bin", fake_gem,
                    "--rubygems-versions-json", versions_path]),
    env: rg_env.merge("FAKE_GEM_LOG" => gem_log, "GEM_HOST_API_KEY" => secret,
                      "FAKE_GEM_FAIL" => "1")
  )
  report("failed RubyGems push surfaces failure with token redacted and preserves staged bytes",
         !st.success? && !out.include?(secret) && !err.include?(secret) &&
         (out + err).include?("[REDACTED]") &&
         sha256_file(File.join(a_dir, "rubygems", "aot_mcp-#{info[:version]}.gem")) == gem_identity[:sha256],
         (err + out).lines.first&.strip)

  tampered_rg_dir = File.join(tmp, "tampered-rg-staging")
  FileUtils.cp_r(a_dir, tampered_rg_dir)
  File.open(File.join(tampered_rg_dir, "rubygems", "aot_mcp-#{info[:version]}.gem"), "r+b") do |f|
    f.seek(120); f.write("X")
  end
  FileUtils.rm_f(gem_log)
  out, err, st = run_candidate(
    *rubygems_args({ repo: info[:repo], version: info[:version], tag: info[:tag],
                     commit: info[:commit], digest: digest },
                   tampered_rg_dir, rg_auth,
                   ["--execute", "--gh", fake_gh, "--gem-bin", fake_gem,
                    "--rubygems-versions-json", versions_path]),
    env: rg_env.merge("FAKE_GEM_LOG" => gem_log, "GEM_HOST_API_KEY" => secret)
  )
  report("RubyGems promotion rejects tampered staged gem before any push",
         !st.success? && !File.exist?(gem_log), (err + out).lines.first&.strip)

  out, err, st = run_tool(
    File.join(TEST_ROOT, "tools/gem_release.rb"),
    "publish", "--staging", gem_staging, "--repo", info[:repo],
    "--version", info[:version], "--tag", info[:tag],
    "--source-commit", info[:commit],
    "--authorization", "authorize-rubygems #{info[:tag]} #{info[:commit]}"
  )
  report("legacy same-run gem_release publish CLI path is disabled",
         !st.success? && (out + err).include?("legacy same-run gem_release.rb publish is disabled"),
         (err + out).lines.first&.strip)
end

puts
if FAILED.empty?
  puts "release_candidate_test: PASS"
else
  puts "release_candidate_test: FAIL (#{FAILED.length})"
  exit 1
end
