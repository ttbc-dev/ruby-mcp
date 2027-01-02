# frozen_string_literal: true

# Byte-bound release candidate generation and promotion (issue #126).
#
#   ruby tools/release_candidate.rb validate ...
#   ruby tools/release_candidate.rb stage ...
#   ruby tools/release_candidate.rb verify-staging ...
#   ruby tools/release_candidate.rb validate-promotion ...
#   ruby tools/release_candidate.rb publish-draft ...
#   ruby tools/release_candidate.rb verify-release ...
#   ruby tools/release_candidate.rb rubygems-publish ...
#
# Candidate generation is read-only (workflow_dispatch on trusted main,
# exact version/tag/source commit, default strict dry-run). It stages the
# exact verified native and RubyGem bytes plus a deterministic canonical
# approval package whose SHA256 approval digest binds both channels,
# source commit/tree, toolchain pins, release notes and verification
# results. Promotion workflows consume that previous run's artifact and
# never rebuild, repackage or substitute bytes. GitHub promotion creates
# an annotated tag and a DRAFT release only; RubyGems promotion requires
# explicit channel authorization, the protected release environment and
# an already-published matching GitHub release. Neither promotion
# overwrites, retags, yanks or automatically republishes.

require "digest"
require "fileutils"
require "json"
require "net/http"
require "open3"
require "rbconfig"
require "time"
require "tmpdir"
require "uri"

require_relative "release_approval"
require_relative "release_build"
require_relative "release_promote"
require_relative "release_publish"
require_relative "gem_release"
require_relative "gem_package"
require_relative "m3_readiness_gate"

module ReleaseCandidate
  SCHEMA_VALIDATION = "aot_mcp-release-validation/1"
  SCHEMA_STAGING_RESULT = "aot_mcp-release-candidate-staging-result/1"
  SCHEMA_PROMOTION_VALIDATION = "aot_mcp-promotion-validation/1"
  SCHEMA_DRAFT_RESULT = "aot_mcp-release-draft-result/1"
  SCHEMA_RELEASE_VERIFICATION = "aot_mcp-release-verification-result/1"
  SCHEMA_RUBYGEMS_RESULT = "aot_mcp-rubygems-publish-result/1"
  VERSION_PATTERN = /\A\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?\z/
  CANDIDATE_MODES = %w[dry-run].freeze
  GITHUB_PROMOTION_MODES = %w[dry-run release-draft].freeze
  RUBYGEMS_PROMOTION_MODES = %w[dry-run rubygems-publish].freeze
  DEFAULT_RETENTION_DAYS = 14
  DEFAULT_MAX_AGE_HOURS = 168.0
  UPLOADS_API_BASE = "https://" + "uploads.github.com"

  class Error < StandardError; end

  module_function

  def fail!(reason)
    raise Error, reason
  end

  def sha256_file(path)
    ReleaseApproval.sha256_file(path)
  end

  def now_time(value = nil)
    ReleaseApproval.now_time(value)
  end

  def parse_json(path, label)
    ReleaseApproval.parse_json(path, label)
  end

  def write_json(path, doc)
    FileUtils.mkdir_p(File.dirname(File.expand_path(path)))
    tmp = "#{path}.tmp.#{Process.pid}"
    File.binwrite(tmp, JSON.pretty_generate(doc) + "\n")
    File.chmod(0o644, tmp)
    File.rename(tmp, path)
  ensure
    FileUtils.rm_f(tmp) if defined?(tmp) && tmp && File.exist?(tmp)
  end

  def copy_file_exact(src, dest)
    FileUtils.mkdir_p(File.dirname(dest))
    FileUtils.cp(src, dest)
    File.chmod(0o644, dest)
    unless File.size(dest) == File.size(src) && sha256_file(dest) == sha256_file(src)
      fail!("copied file #{dest} does not match source bytes #{src}")
    end
    dest
  end

  def copy_tree_exact(src_root, dest_root, label)
    src_root = File.expand_path(src_root)
    dest_root = File.expand_path(dest_root)
    fail!("#{label} source directory #{src_root} absent") unless File.directory?(src_root)
    entries = []
    Dir.glob(File.join(src_root, "**", "*"), File::FNM_DOTMATCH).sort.each do |path|
      base = File.basename(path)
      next if base == "." || base == ".."
      stat = File.lstat(path)
      rel = path.delete_prefix("#{src_root}/")
      if stat.symlink?
        fail!("#{label} contains symlink #{rel}; refusing non-plain staging input")
      elsif stat.directory?
        FileUtils.mkdir_p(File.join(dest_root, rel))
      elsif stat.file?
        copy_file_exact(path, File.join(dest_root, rel))
        entries << rel
      else
        fail!("#{label} contains non-plain entry #{rel}")
      end
    end
    entries.sort
  end

  def stable_version(v)
    v.split(".").map(&:to_i)
  end

  def toolchain_doc(repo)
    path = File.join(File.expand_path(repo), "docs", "pins", "toolchain.json")
    parse_json(path, "toolchain pins")
  end

  def required_ruby_versions(repo)
    pins = toolchain_doc(repo)
    entries = pins.dig("cruby", "supported_series")
    fail!("toolchain pins missing cruby.supported_series") unless entries.is_a?(Array) && !entries.empty?
    entries.map { |e| fail!("malformed cruby supported_series entry") unless e.is_a?(Hash); e["latest_patch"].to_s }
           .tap { |v| fail!("malformed cruby patch versions") unless v.all? { |x| x.match?(/\A\d+\.\d+\.\d+\z/) } }
           .sort_by { |v| stable_version(v) }
  end

  def oracle_requirement(repo)
    pins = toolchain_doc(repo)
    oracle = pins.dig("cruby", "semantic_oracle")
    fail!("toolchain pins missing cruby.semantic_oracle") unless oracle.is_a?(Hash)
    version = oracle["version"].to_s
    invocation = oracle["invocation"].to_s
    fail!("toolchain pins semantic_oracle version malformed") unless version.match?(/\A\d+\.\d+\.\d+\z/)
    fail!("toolchain pins semantic_oracle invocation lacks --enable-frozen-string-literal") unless invocation.include?("--enable-frozen-string-literal")
    { "version" => version, "flags" => ["--enable-frozen-string-literal"] }
  end

  # ---------------------------------------------------------------------
  # GitHub API helper via gh (read-only except explicit promotion writes)
  # ---------------------------------------------------------------------

  def gh_api_raw(gh, args, env: {}, stdin_data: nil)
    Open3.capture3(env, gh, "api", *args, **{ stdin_data: stdin_data }.compact)
  rescue SystemCallError => e
    fail!("cannot execute gh (#{gh}): #{e.message}")
  end

  def gh_api_json(gh, path, method: nil, body: nil, allow_not_found: false)
    args = []
    args += ["--method", method] if method
    args += ["--input", "-"] if body
    args << path
    env = { "GH_TOKEN" => ENV["GH_TOKEN"].to_s }
    stdin_data = body ? JSON.generate(body) : nil
    out, err, status = gh_api_raw(gh, args, env: env, stdin_data: stdin_data)
    unless status.success?
      text = err + out
      return nil if allow_not_found && text.match?(/404|Not Found/i)
      fail!("gh api #{path} failed (exit #{status.exitstatus}): #{text.lines.first&.strip}")
    end
    doc = JSON.parse(out)
    doc
  rescue JSON::ParserError => e
    fail!("gh api #{path} returned invalid JSON: #{e.message.lines.first&.strip}")
  end

  def gh_get_ref(gh, repository, tag)
    gh_api_json(gh, "repos/#{repository}/git/ref/tags/#{URI.encode_www_form_component(tag)}", allow_not_found: true)
  end

  def gh_get_tag_object(gh, repository, sha)
    gh_api_json(gh, "repos/#{repository}/git/tags/#{sha}", allow_not_found: true)
  end

  def gh_paginated_array(gh, base_path, extract: nil, label:)
    results = []
    page = 1
    loop do
      sep = base_path.include?("?") ? "&" : "?"
      doc = gh_api_json(gh, "#{base_path}#{sep}per_page=100&page=#{page}")
      items = extract ? extract.call(doc) : doc
      fail!("gh #{label} response was not an array") unless items.is_a?(Array)
      results.concat(items)
      break if items.size < 100
      page += 1
      fail!("gh #{label} pagination exceeded bounded page limit") if page > 50
    end
    results
  end

  def gh_list_releases(gh, repository)
    gh_paginated_array(gh, "repos/#{repository}/releases", label: "releases")
  end

  def gh_find_release(gh, repository, tag)
    matches = gh_list_releases(gh, repository).select { |r| r.is_a?(Hash) && r["tag_name"] == tag }
    return nil if matches.empty?
    matches.max_by { |r| r["id"].to_i }
  end

  def gh_list_release_assets(gh, repository, release_id)
    gh_paginated_array(gh, "repos/#{repository}/releases/#{release_id}/assets", label: "release assets")
  end

  def gh_get_run(gh, repository, run_id)
    doc = gh_api_json(gh, "repos/#{repository}/actions/runs/#{run_id}")
    fail!("gh run response was not a JSON object") unless doc.is_a?(Hash)
    doc
  end

  def gh_list_run_artifacts(gh, repository, run_id)
    gh_paginated_array(
      gh, "repos/#{repository}/actions/runs/#{run_id}/artifacts",
      extract: lambda do |doc|
        doc.is_a?(Hash) ? doc["artifacts"] : doc
      end,
      label: "run artifacts"
    )
  end

  def gh_create_tag_object(gh, repository, tag, source_commit, now)
    body = {
      "tag" => tag,
      "message" => "aot_mcp #{tag}\n",
      "object" => source_commit,
      "type" => "commit",
      "tagger" => {
        "name" => "aot_mcp release-candidate",
        "email" => "release@example.invalid",
        "date" => ReleaseApproval.format_time(now)
      }
    }
    doc = gh_api_json(gh, "repos/#{repository}/git/tags", method: "POST", body: body)
    fail!("gh create annotated tag object did not return sha") unless doc.is_a?(Hash) && doc["sha"].is_a?(String)
    doc
  end

  def gh_create_ref(gh, repository, ref, sha)
    gh_api_json(gh, "repos/#{repository}/git/refs", method: "POST", body: { "ref" => ref, "sha" => sha })
  end

  def gh_create_release(gh, repository, tag, source_commit, name, notes_text)
    body = {
      "tag_name" => tag,
      "target_commitish" => source_commit,
      "name" => name,
      "body" => notes_text,
      "draft" => true,
      "prerelease" => false
    }
    gh_api_json(gh, "repos/#{repository}/releases", method: "POST", body: body)
  end

  def gh_upload_asset(gh, repository, release_id, name, path)
    args = [
      "--method", "POST",
      "-H", "Content-Type: application/octet-stream",
      "--input", path,
      "#{UPLOADS_API_BASE}/repos/#{repository}/releases/#{release_id}/assets?name=#{URI.encode_www_form_component(name)}"
    ]
    out, err, status = gh_api_raw(gh, args, env: { "GH_TOKEN" => ENV["GH_TOKEN"].to_s })
    unless status.success?
      fail!("gh upload asset #{name} failed (exit #{status.exitstatus}): #{(err + out).lines.first&.strip}")
    end
    doc = JSON.parse(out)
    fail!("gh upload asset #{name} returned malformed JSON") unless doc.is_a?(Hash)
    doc
  rescue JSON::ParserError => e
    fail!("gh upload asset #{name} returned invalid JSON: #{e.message.lines.first&.strip}")
  end

  def gh_download_asset(gh, repository, asset_id)
    out, err, status = gh_api_raw(
      gh,
      ["-H", "Accept: application/octet-stream", "repos/#{repository}/releases/assets/#{asset_id}"],
      env: { "GH_TOKEN" => ENV["GH_TOKEN"].to_s }
    )
    unless status.success?
      fail!("gh download asset #{asset_id} failed (exit #{status.exitstatus}): #{err.lines.first&.strip}")
    end
    out.b
  end

  def asset_digest(asset)
    value = asset["digest"].to_s
    match = value.match(/\Asha256:([0-9a-f]{64})\z/i)
    match && match[1].downcase
  end

  def check_asset_meta!(asset, expected_name:, expected_size:, expected_sha:, label:)
    fail!("#{label} asset name #{asset['name'].inspect} != #{expected_name.inspect}") unless asset["name"] == expected_name
    unless asset["size"].to_i == expected_size
      fail!("#{label} asset #{expected_name} size #{asset['size'].inspect} != #{expected_size}")
    end
    digest = asset_digest(asset)
    fail!("#{label} asset #{expected_name} missing/unmatched sha256 digest") unless digest == expected_sha
  end

  # ---------------------------------------------------------------------
  # Git helpers
  # ---------------------------------------------------------------------

  def trusted_main_ref(repo, explicit = nil)
    candidates = explicit && !explicit.to_s.empty? ? [explicit.to_s] : %w[origin/main main]
    candidates.each do |ref|
      _out, _err, status = ReleaseBuild.git(repo, "rev-parse", "--verify", "#{ref}^{commit}")
      return ref if status.success?
    end
    fail!("cannot resolve trusted main ref (#{candidates.join(', ')}); fetch origin main before validation")
  end

  def validate_main_ancestry!(repo, source_commit, main_ref = nil)
    ref = trusted_main_ref(repo, main_ref)
    main_out, _err, main_status = ReleaseBuild.git(repo, "rev-parse", "--verify", "#{ref}^{commit}")
    fail!("cannot resolve trusted main ref #{ref.inspect}; fetch origin main before validation") unless main_status.success?
    main_sha = main_out.strip
    _out, _err, ancestor = ReleaseBuild.git(repo, "merge-base", "--is-ancestor", source_commit, main_sha)
    unless ancestor.success?
      fail!("source commit #{source_commit} is not an ancestor of trusted #{ref} (#{main_sha}) — untrusted branch/source")
    end
    main_sha
  end

  def tag_ref_local(repo, tag)
    out, _err, status = ReleaseBuild.git(repo, "rev-parse", "--verify", "refs/tags/#{tag}^{commit}")
    return nil unless status.success?
    out.strip
  end

  def git_tag_type(repo, tag)
    out, _err, status = ReleaseBuild.git(repo, "cat-file", "-t", "refs/tags/#{tag}")
    status.success? ? out.strip : nil
  end

  # ---------------------------------------------------------------------
  # validate (candidate generation preflight)
  # ---------------------------------------------------------------------

  def validate_candidate!(opts)
    repo = File.expand_path(opts.fetch(:repo))
    version = opts.fetch(:version).to_s
    tag = opts.fetch(:tag).to_s
    source_commit = opts.fetch(:source_commit).to_s
    mode = opts[:mode] || "dry-run"
    ref = opts[:ref].to_s
    event_name = opts[:event_name].to_s
    github_sha = opts[:github_sha].to_s
    repository = (opts[:repository] || ReleaseApproval::REPOSITORY).to_s
    override = opts[:candidate_override] == true
    now = now_time(opts[:now])
    max_age_hours = (opts[:max_staging_age_hours] || DEFAULT_MAX_AGE_HOURS).to_f

    fail!("candidate release workflow only accepts mode dry-run") unless CANDIDATE_MODES.include?(mode)
    fail!("candidate input version #{version.inspect} invalid") unless version.match?(VERSION_PATTERN)
    fail!("tag #{tag.inspect} must equal v<version> (v#{version})") unless tag == "v#{version}"
    fail!("candidate workflow only accepts workflow_dispatch") unless event_name == "workflow_dispatch"
    fail!("untrusted ref rejected: expected refs/heads/<branch>, got #{ref.inspect}") unless ref.start_with?("refs/heads/")
    unless override
      fail!("strict dry-run must be dispatched from refs/heads/main, got #{ref}") unless ref == "refs/heads/main"
      fail!("strict dry-run source_commit must equal the dispatched commit #{github_sha}") unless source_commit == github_sha
    else
      fail!("candidate_override source_commit must equal the dispatched commit #{github_sha}") unless source_commit == github_sha
    end
    fail!("github_sha must be a full 40-hex commit") unless github_sha.match?(/\A[0-9a-f]{40}\z/)
    fail!("repository #{repository.inspect} invalid") unless repository.match?(ReleaseApproval::REPO_PATTERN)

    inputs = ReleaseBuild.validate_common_inputs(
      repo: repo, version: version, tag: tag, source_commit: source_commit,
      ignore_existing_tag: true
    )
    pins = inputs["pins"]
    repo_tree = M3Readiness.source_tree_digest(repo)
    notes_rel = "docs/release-notes/#{tag}.md"
    notes_path = File.join(repo, notes_rel)
    fail!("missing release notes: #{notes_rel}") unless File.file?(notes_path)
    notes_text = File.read(notes_path)
    fail!("release notes do not mention version #{version}") unless notes_text.include?(version)
    toolchain_path = File.join(repo, "docs", "pins", "toolchain.json")
    toolchain_sha = sha256_file(toolchain_path)
    gemspec_path = File.join(repo, "aot_mcp.gemspec")
    fail!("missing aot_mcp.gemspec") unless File.file?(gemspec_path)
    fail!("aot_mcp.gemspec must derive version from AotMCP::VERSION") unless File.read(gemspec_path).include?("AotMCP::VERSION")

    main_sha = nil
    if override
      # candidate_override is a dry-run-only infrastructure rehearsal; it
      # may run on a pushed branch head and tolerate existing tag/release.
    else
      main_sha = validate_main_ancestry!(repo, source_commit, opts[:main_ref])
    end

    local_tag = tag_ref_local(repo, tag)
    warnings = []
    if override
      warnings << "candidate-override-existing-tag-ignored" if local_tag
    else
      fail!("tag #{tag} already exists locally; strict dry-run requires an unused tag") if local_tag
    end

    if opts[:gh] && !opts[:gh].to_s.empty?
      gh = opts[:gh].to_s
      existing_ref = gh_get_ref(gh, repository, tag)
      existing_release = gh_find_release(gh, repository, tag)
      if override
        warnings << "candidate-override-existing-tag-ignored" if existing_ref
        warnings << "candidate-override-existing-release-ignored" if existing_release
      else
        fail!("tag #{tag} already exists on GitHub; strict dry-run requires an unused tag") if existing_ref
        fail!("release #{tag} already exists on GitHub; strict dry-run requires an unused release") if existing_release
      end
    end

    {
      "schema" => SCHEMA_VALIDATION,
      "mode" => mode,
      "valid" => true,
      "version" => version,
      "tag" => tag,
      "source_commit" => source_commit,
      "source_tree_sha256" => repo_tree,
      "ref" => ref,
      "github_sha" => github_sha,
      "event" => event_name,
      "repository" => repository,
      "candidate_override" => override,
      "publication_eligible" => !override && ref == "refs/heads/main" && repository == ReleaseApproval::REPOSITORY,
      "eligibility_reasons" => (override ? ["candidate-override-dry-run"] : []) + (repository == ReleaseApproval::REPOSITORY ? [] : ["non-canonical-repository"]),
      "pins" => pins,
      "toolchain_sha256" => toolchain_sha,
      "release_notes" => { "path" => notes_rel, "sha256" => ReleaseApproval.sha256_hex(notes_text) },
      "main_ref" => main_sha,
      "warnings" => warnings.uniq,
      "validated_at" => ReleaseApproval.format_time(now),
      "max_staging_age_hours" => max_age_hours
    }
  end

  # ---------------------------------------------------------------------
  # stage
  # ---------------------------------------------------------------------

  def resolve_input_artifact!(opts, key, expected_name, run_id, run_attempt, default_retention, max_age_hours, now)
    explicit = Array(opts[:artifact_id]).map { |spec| k, v = spec.to_s.split("=", 2); [k.to_sym, v] }.to_h
    list_path = opts[:artifact_list_json]
    fail!("--artifact-list-json is required to verify input artifact identity/expiry/freshness (explicit --artifact-id alone is not accepted)") if list_path.nil? || list_path.to_s.empty?
    list_doc = parse_json(list_path, "artifact list")
    list = list_doc.is_a?(Hash) ? list_doc["artifacts"] : list_doc
    fail!("artifact list JSON must contain an artifacts array") unless list.is_a?(Array)
    matches = list.select { |a| a.is_a?(Hash) && a["name"] == expected_name }
    fail!("artifact #{expected_name} not found uniquely in run #{run_id}") unless matches.size == 1
    artifact = matches[0]
    fail!("input artifact #{expected_name} is expired") if artifact["expired"] == true
    created_raw = artifact["created_at"]
    fail!("input artifact #{expected_name} missing created_at for freshness validation") unless created_raw.is_a?(String)
    age = (now - ReleaseApproval.parse_time(created_raw, "artifact created_at")) / 3600.0
    fail!("input artifact #{expected_name} is stale/future-dated (age #{age.round(2)}h; max #{max_age_hours}h)") if age > max_age_hours || age < -0.1
    id = artifact["id"].to_s
    fail!("artifact #{expected_name} id invalid") unless id.match?(/\A\d+\z/)
    if explicit[key] && explicit[key] != id
      fail!("explicit artifact id for #{key} (#{explicit[key]}) disagrees with run artifact #{expected_name} (#{id})")
    end
    {
      "id" => id,
      "name" => expected_name,
      "run_id" => run_id.to_s,
      "run_attempt" => run_attempt.to_s,
      "retention_days" => (artifact["retention_days"] || default_retention).to_i,
      "expired" => false,
      "created_at" => created_raw
    }
  end

  def validate_verification_records!(paths, repo:, version:, source_commit:)
    required_versions = required_ruby_versions(repo)
    oracle = oracle_requirement(repo)
    records = {}
    paths.each do |path|
      doc = parse_json(path, "verification record")
      fail!("verification record #{path} schema #{doc['schema'].inspect} != #{ReleaseApproval::VERIFICATION_RECORD_SCHEMA}") unless doc["schema"] == ReleaseApproval::VERIFICATION_RECORD_SCHEMA
      fail!("verification record #{path} version mismatch") unless doc["version"] == version
      fail!("verification record #{path} tag mismatch") unless doc["tag"] == "v#{version}"
      fail!("verification record #{path} source commit mismatch") unless doc["source_git_commit"] == source_commit
      fail!("verification record #{path} status #{doc['status'].inspect} != PASS") unless doc["status"] == "PASS"
      kind = doc["kind"]
      key = case kind
      when "cruby-matrix"
        rv = doc["ruby_version"].to_s
        fail!("cruby-matrix record #{path} has unpinned ruby_version #{rv.inspect}") unless required_versions.include?(rv)
        fail!("cruby-matrix record #{path} missing tools/check.rb evidence") unless doc["check"] == "tools/check.rb"
        includes = doc["includes"]
        unless includes.is_a?(Array) &&
               %w[license-notice-provenance release-automation product-tests].all? { |m| includes.include?(m) }
          fail!("cruby-matrix record #{path} missing required check inclusions (license-notice-provenance/product-tests/release-automation)")
        end
        "cruby-#{rv}"
      when "frozen-string-literal-oracle"
        rv = doc["ruby_version"].to_s
        unless rv == oracle["version"] && doc["rubyopt"].to_s.include?("--enable-frozen-string-literal")
          fail!("frozen-string-literal oracle record #{path} must use #{oracle['version']} with --enable-frozen-string-literal")
        end
        fail!("oracle record #{path} missing tools/check.rb evidence") unless doc["check"] == "tools/check.rb"
        "oracle-#{rv}"
      when "gem-packaging-controls"
        check = doc["check"].to_s
        unless %w[gem_packaging_test.rb gem_release_test.rb release_candidate_test.rb].all? { |name| check.include?(name) }
          fail!("gem-packaging-controls record #{path} missing required control suites")
        end
        "gem-packaging-controls"
      else
        fail!("unknown verification record kind #{kind.inspect} in #{path}")
      end
      fail!("duplicate verification record for #{key}") if records.key?(key)
      records[key] = { "path" => path, "doc" => doc, "sha256" => sha256_file(path), "bytes" => File.size(path) }
    end
    missing = required_versions.map { |v| "cruby-#{v}" } +
              ["oracle-#{oracle['version']}", "gem-packaging-controls"] - records.keys
    fail!("missing required verification record(s): #{missing.join(', ')}") unless missing.empty?
    records
  end

  def stage_candidate!(opts)
    repo = File.expand_path(opts.fetch(:repo))
    version = opts.fetch(:version).to_s
    tag = opts.fetch(:tag).to_s
    source_commit = opts.fetch(:source_commit).to_s
    run_id = opts.fetch(:run_id).to_s
    run_attempt = opts.fetch(:run_attempt).to_s
    repository = opts.fetch(:repository).to_s
    ref = opts.fetch(:ref).to_s
    event_name = opts.fetch(:event_name).to_s
    github_sha = opts.fetch(:github_sha).to_s
    override = opts[:candidate_override] == true
    recorded_at = now_time(opts[:recorded_at] || opts[:now])
    max_age_hours = (opts[:max_age_hours] || DEFAULT_MAX_AGE_HOURS).to_f
    retention_days = (opts[:retention_days] || DEFAULT_RETENTION_DAYS).to_i
    out_dir = ReleasePromote.safe_staging_path!(File.expand_path(opts.fetch(:out)), repo)
    ReleasePromote.remove_stale_tree!(out_dir, "stale candidate staging")

    fail!("candidate stage only accepts workflow_dispatch") unless event_name == "workflow_dispatch"
    fail!("candidate stage run_id/run_attempt must be numeric") unless run_id.match?(/\A\d+\z/) && run_attempt.match?(/\A\d+\z/)
    fail!("candidate stage version invalid") unless version.match?(VERSION_PATTERN)
    fail!("candidate stage tag mismatch") unless tag == "v#{version}"
    fail!("candidate stage source_commit must be full 40-hex") unless source_commit.match?(/\A[0-9a-f]{40}\z/)
    fail!("candidate stage github_sha mismatch") unless github_sha == source_commit
    fail!("candidate stage ref invalid") unless ref.start_with?("refs/heads/")
    fail!("strict candidate stage must be from refs/heads/main") if !override && ref != "refs/heads/main"
    fail!("candidate stage repository invalid") unless repository.match?(ReleaseApproval::REPO_PATTERN)
    fail!("candidate stage retention_days must be >= max age") if retention_days < 1 || max_age_hours / 24.0 > retention_days

    inputs = ReleaseBuild.validate_common_inputs(
      repo: repo, version: version, tag: tag, source_commit: source_commit,
      ignore_existing_tag: override
    )
    validate_main_ancestry!(repo, source_commit, opts[:main_ref]) unless override
    pins = inputs["pins"]
    repo_tree = M3Readiness.source_tree_digest(repo)
    registered_candidate = "release-candidate-#{run_id}-#{run_attempt}"
    native_expected = "release-candidate-native-#{run_id}-#{run_attempt}"
    gem_expected = "release-candidate-gem-#{run_id}-#{run_attempt}"
    stage_now = now_time(opts[:now] || opts[:recorded_at])
    native_input = resolve_input_artifact!(opts, :native, native_expected, run_id, run_attempt, retention_days, max_age_hours, stage_now)
    gem_input = resolve_input_artifact!(opts, :gem, gem_expected, run_id, run_attempt, retention_days, max_age_hours, stage_now)

    native_staging = File.expand_path(opts.fetch(:native_staging))
    gem_staging = File.expand_path(opts.fetch(:gem_staging))
    native_validation = ReleasePublish.validate_staging_content(
      staging: native_staging, repo: repo, version: version, tag: tag,
      source_commit: source_commit, require_tag: false,
      ignore_existing_tag: override
    )
    gem_validation = GemRelease.verify_staging_dir!(
      gem_staging, repo: repo, version: version, tag: tag,
      source_commit: source_commit, require_current_checks: false,
      ignore_existing_tag: override
    )
    records = validate_verification_records!(
      Array(opts[:verification_record]), repo: repo, version: version,
      source_commit: source_commit
    )

    notes_rel = "docs/release-notes/#{tag}.md"
    notes_path = File.join(repo, notes_rel)
    notes_sha = sha256_file(notes_path)
    toolchain_path = File.join(repo, "docs", "pins", "toolchain.json")
    toolchain_sha = sha256_file(toolchain_path)
    toolchain = toolchain_doc(repo)
    oracle = oracle_requirement(repo)
    eligibility_reasons = []
    eligibility_reasons << "candidate-override-dry-run" if override
    eligibility_reasons << "untrusted-ref" unless ref == "refs/heads/main"
    eligibility_reasons << "non-canonical-repository" unless repository == ReleaseApproval::REPOSITORY
    publication_eligible = eligibility_reasons.empty?

    staging_parent = File.dirname(out_dir)
    FileUtils.mkdir_p(staging_parent)
    tmp = "#{out_dir}.tmp.#{Process.pid}"
    FileUtils.rm_rf(tmp)
    FileUtils.mkdir_p(tmp)
    done = false
    begin
      github_dir = File.join(tmp, "github")
      rubygems_dir = File.join(tmp, "rubygems")
      verification_dir = File.join(tmp, "verification")
      FileUtils.mkdir_p([github_dir, rubygems_dir, verification_dir])
      copy_tree_exact(native_staging, github_dir, "native staging")
      copy_tree_exact(gem_staging, rubygems_dir, "gem staging")

      record_artifacts = {}
      records.each do |key, entry|
        dest_name = "#{key}.json"
        dest = File.join(verification_dir, dest_name)
        copy_file_exact(entry["path"], dest)
        record_artifacts[key] = {
          "name" => dest_name,
          "path" => "verification/#{dest_name}",
          "sha256" => entry["sha256"],
          "bytes" => entry["bytes"],
          "kind" => entry["doc"]["kind"]
        }
      end

      native_manifest = native_validation["manifest"]
      gem_manifest = gem_validation["manifest"]
      gem_doc = gem_manifest["gem"]
      gem_staged_path = File.join(rubygems_dir, gem_doc["filename"])
      gem_sha = sha256_file(gem_staged_path)
      fail!("staged gem bytes changed during candidate staging") unless gem_sha == gem_doc["sha256"] && File.size(gem_staged_path) == gem_doc["bytes"]

      # Build the exact GitHub release asset set (user-facing assets +
      # checksum + manifest). Evidence stays staged but is never uploaded
      # as a GitHub release asset.
      gh_assets = native_manifest["assets"].map do |a|
        { "name" => a["name"], "path" => "github/#{a['name']}", "sha256" => a["sha256"], "bytes" => a["bytes"], "kind" => a["kind"] }
      end
      checksums_path = File.join(github_dir, "SHA256SUMS")
      manifest_path = File.join(github_dir, "release-manifest.json")
      gh_assets << { "name" => "SHA256SUMS", "path" => "github/SHA256SUMS", "sha256" => sha256_file(checksums_path), "bytes" => File.size(checksums_path), "kind" => "checksum" }
      gh_assets << { "name" => "release-manifest.json", "path" => "github/release-manifest.json", "sha256" => sha256_file(manifest_path), "bytes" => File.size(manifest_path), "kind" => "manifest" }
      gh_assets.sort_by! { |a| a["name"] }
      fail!("github release asset names not unique") unless gh_assets.map { |a| a["name"] }.uniq.size == gh_assets.size

      reports = gem_manifest["install_reports"].map do |r|
        r.merge("path" => "rubygems/#{r['name']}")
      end.sort_by { |r| r["name"] }

      required_verifications = []
      record_artifacts.each do |key, entry|
        next if key == "gem-packaging-controls"
        required_verifications << { "name" => key, "status" => "PASS", "evidence_path" => entry["path"], "evidence_sha256" => entry["sha256"] }
      end
      cruby_primary = record_artifacts["cruby-#{required_ruby_versions(repo).first}"]
      required_verifications << { "name" => "license-notice-provenance", "status" => "PASS", "evidence_path" => cruby_primary["path"], "evidence_sha256" => cruby_primary["sha256"] }
      required_verifications << { "name" => "gem-packaging-controls", "status" => "PASS", "evidence_path" => record_artifacts["gem-packaging-controls"]["path"], "evidence_sha256" => record_artifacts["gem-packaging-controls"]["sha256"] }
      ReleaseBuild::TARGET_ORDER.each do |label|
        %w[verification-manifest.json aggregate.json native-report.json candidate-manifest.json].each do |file|
          rel = "github/evidence/#{label}/#{file}"
          path = File.join(tmp, rel)
          fail!("native staging evidence #{rel} missing") unless File.file?(path)
          required_verifications << {
            "name" => "native-#{label}-#{file.sub('.json', '')}",
            "status" => "PASS",
            "evidence_path" => rel,
            "evidence_sha256" => sha256_file(path)
          }
        end
      end
      %w[github/evidence/m3-readiness-report.json github/evidence/evidence-inventory.json].each do |rel|
        path = File.join(tmp, rel)
        fail!("native staging evidence #{rel} missing") unless File.file?(path)
        required_verifications << {
          "name" => rel.include?("readiness") ? "m3-readiness" : "evidence-inventory",
          "status" => "PASS",
          "evidence_path" => rel,
          "evidence_sha256" => sha256_file(path)
        }
      end
      reports.each do |r|
        required_verifications << {
          "name" => "rubygem-install-#{r['ruby_version']}",
          "status" => "PASS",
          "evidence_path" => r["path"],
          "evidence_sha256" => r["sha256"]
        }
      end
      required_verifications << {
        "name" => "release-notes",
        "status" => "PASS",
        "evidence_path" => "github/RELEASE_NOTES.md",
        "evidence_sha256" => sha256_file(File.join(github_dir, "RELEASE_NOTES.md"))
      }

      verification_record = {
        "schema" => ReleaseApproval::VERIFICATION_RECORD_SCHEMA,
        "kind" => "release-candidate-verification-summary",
        "version" => version,
        "tag" => tag,
        "source_git_commit" => source_commit,
        "source_tree_sha256" => repo_tree,
        "repository" => repository,
        "recorded_at" => ReleaseApproval.format_time(recorded_at),
        "workflow" => {
          "path" => ".github/workflows/release-candidate.yml",
          "run_id" => run_id,
          "run_attempt" => run_attempt,
          "run_url" => opts[:run_url].to_s,
          "ref" => ref,
          "event" => event_name,
          "github_sha" => github_sha,
          "head_branch" => override ? ref.sub("refs/heads/", "") : "main"
        },
        "retention_days" => retention_days,
        "input_artifacts" => {
          "native" => native_input,
          "gem" => gem_input
        },
        "verification_records" => record_artifacts,
        "toolchain_sha256" => toolchain_sha,
        "release_notes" => { "path" => notes_rel, "sha256" => notes_sha },
        "required_verifications" => required_verifications
      }
      verification_record_path = File.join(tmp, "verification-record.json")
      write_json(verification_record_path, verification_record)

      github_channel = {
        "channel" => "github-release",
        "intended_action" => "create-draft-release-and-annotated-tag",
        "version" => version,
        "tag" => tag,
        "source_git_commit" => source_commit,
        "staging_run_id" => run_id,
        "staging_run_attempt" => run_attempt,
        "candidate_artifact_name" => registered_candidate,
        "input_artifact" => native_input,
        "retention_days" => native_input["retention_days"],
        "release_assets" => gh_assets,
        "manifest" => { "path" => "github/release-manifest.json", "sha256" => sha256_file(manifest_path), "bytes" => File.size(manifest_path) },
        "checksums" => { "path" => "github/SHA256SUMS", "sha256" => sha256_file(checksums_path), "bytes" => File.size(checksums_path) },
        "native_manifest_sha256" => sha256_file(manifest_path)
      }
      rubygems_channel = {
        "channel" => "rubygems",
        "intended_action" => "publish-exact-gem",
        "publish_host" => "https://rubygems.org",
        "version" => version,
        "tag" => tag,
        "source_git_commit" => source_commit,
        "staging_run_id" => run_id,
        "staging_run_attempt" => run_attempt,
        "candidate_artifact_name" => registered_candidate,
        "input_artifact" => gem_input,
        "retention_days" => gem_input["retention_days"],
        "gem" => { "name" => gem_doc["filename"], "path" => "rubygems/#{gem_doc['filename']}", "sha256" => gem_doc["sha256"], "bytes" => gem_doc["bytes"] },
        "manifest" => { "path" => "rubygems/gem-release-manifest.json", "sha256" => sha256_file(File.join(rubygems_dir, "gem-release-manifest.json")), "bytes" => File.size(File.join(rubygems_dir, "gem-release-manifest.json")) },
        "checksums" => { "path" => "rubygems/SHA256SUMS", "sha256" => sha256_file(File.join(rubygems_dir, "SHA256SUMS")), "bytes" => File.size(File.join(rubygems_dir, "SHA256SUMS")) },
        "install_reports" => reports,
        "required_ruby_versions" => gem_manifest["required_ruby_versions"],
        "verified_ruby_versions" => gem_manifest["verified_ruby_versions"]
      }

      package = {
        "schema" => ReleaseApproval::SCHEMA,
        "kind" => "release-approval-package",
        "package_version" => 1,
        "repository" => repository,
        "version" => version,
        "tag" => tag,
        "source_git_commit" => source_commit,
        "source_tree_sha256" => repo_tree,
        "recorded_at" => ReleaseApproval.format_time(recorded_at),
        "expires_at" => ReleaseApproval.format_time(recorded_at + max_age_hours * 3600),
        "retention_days" => retention_days,
        "candidate_override" => override,
        "publication_eligible" => publication_eligible,
        "eligibility_reasons" => eligibility_reasons,
        "pins" => pins,
        "source" => {
          "commit" => source_commit,
          "tree_clean" => true,
          "source_tree_sha256" => repo_tree,
          "pins" => pins,
          "toolchain" => { "path" => "docs/pins/toolchain.json", "sha256" => toolchain_sha },
          "spinel_pin" => {
            "commit" => pins["spinel_commit"],
            "ref" => pins["spinel_ref"]
          },
          "ruby" => {
            "required_versions" => required_ruby_versions(repo),
            "oracle" => oracle
          }
        },
        "release_notes" => { "path" => notes_rel, "sha256" => notes_sha },
        "provenance" => {
          "workflow" => ".github/workflows/release-candidate.yml",
          "run_id" => run_id,
          "run_attempt" => run_attempt,
          "run_url" => opts[:run_url].to_s,
          "ref" => ref,
          "event" => event_name,
          "github_sha" => github_sha,
          "head_branch" => override ? ref.sub("refs/heads/", "") : "main",
          "candidate_artifact_name" => registered_candidate,
          "candidate_override" => override
        },
        "channels" => {
          "github-release" => github_channel,
          "rubygems" => rubygems_channel
        },
        "required_verifications" => required_verifications,
        "verification_record" => {
          "path" => "verification-record.json",
          "sha256" => sha256_file(verification_record_path),
          "bytes" => File.size(verification_record_path)
        }
      }
      package["approval_digest"] = ReleaseApproval.compute_digest(package)
      package_path = File.join(tmp, "approval-package.json")
      write_json(package_path, package)

      # Validate the just-written package against the repository and
      # channels before exposing it as a staging artifact.
      verify_staging!(
        staging: tmp, repo: repo, repository: repository, version: version,
        tag: tag, source_commit: source_commit,
        require_publication_eligible: false,
        expected_approval_digest: package["approval_digest"],
        now: opts[:now]
      )
      fail!("candidate staging path #{out_dir} unexpectedly exists") if File.exist?(out_dir)
      File.rename(tmp, out_dir)
      done = true
      {
        "schema" => SCHEMA_STAGING_RESULT,
        "result" => "PASS",
        "approval_digest" => package["approval_digest"],
        "publication_eligible" => package["publication_eligible"],
        "candidate_artifact_name" => registered_candidate,
        "staging" => out_dir,
        "artifact_names" => gh_assets.map { |a| a["name"] }.sort,
        "gem" => { "name" => gem_doc["filename"], "sha256" => gem_doc["sha256"], "bytes" => gem_doc["bytes"] },
        "input_artifacts" => { "native" => native_input, "gem" => gem_input }
      }
    ensure
      FileUtils.rm_rf(tmp) unless done
      FileUtils.rm_rf(out_dir) unless done
    end
  end

  # ---------------------------------------------------------------------
  # verify-staging
  # ---------------------------------------------------------------------

  def verify_staging!(staging:, repo:, version:, tag:, source_commit:, repository: nil,
                      require_publication_eligible: false, expected_approval_digest: nil,
                      expected_run_id: nil, expected_artifact_name: nil,
                      expected_channel: nil, authorization: nil, now: nil,
                      max_age_hours: nil, require_source_binding: true, main_ref: nil)
    package, digest = ReleaseApproval.validate_package!(
      staging, repository: repository, version: version, tag: tag,
      source_commit: source_commit,
      require_publication_eligible: require_publication_eligible,
      expected_approval_digest: expected_approval_digest,
      expected_run_id: expected_run_id,
      expected_artifact_name: expected_artifact_name,
      expected_channel: expected_channel,
      authorization: authorization,
      now: now,
      max_age_hours: max_age_hours,
      require_source_binding: require_source_binding,
      repo: repo
    )
    fail!("--repo is required for channel verification") if repo.nil? || repo.empty?
    if require_source_binding
      git_dir = File.join(File.expand_path(staging), "github")
      gem_dir = File.join(File.expand_path(staging), "rubygems")
      override = package["candidate_override"] == true
      validate_main_ancestry!(repo, package["source_git_commit"], main_ref) unless override
      ReleasePublish.validate_staging_content(
        staging: git_dir, repo: repo, version: package["version"],
        tag: package["tag"], source_commit: package["source_git_commit"],
        require_tag: false, ignore_existing_tag: override
      )
      GemRelease.verify_staging_dir!(
        gem_dir, repo: repo, version: package["version"],
        tag: package["tag"], source_commit: package["source_git_commit"],
        require_current_checks: false, ignore_existing_tag: override
      )
    end
    [package, digest]
  end

  # ---------------------------------------------------------------------
  # validate-promotion
  # ---------------------------------------------------------------------

  def validate_promotion!(opts)
    repo = File.expand_path(opts.fetch(:repo))
    version = opts.fetch(:version).to_s
    tag = opts.fetch(:tag).to_s
    source_commit = opts.fetch(:source_commit).to_s
    mode = opts[:mode].to_s
    channel = opts.fetch(:channel).to_s
    ref = opts[:ref].to_s
    event_name = opts[:event_name].to_s
    github_sha = opts[:github_sha].to_s
    repository = (opts[:repository] || ReleaseApproval::REPOSITORY).to_s
    run_id = opts[:candidate_run_id].to_s
    artifact_name = opts[:candidate_artifact_name].to_s
    digest = opts[:approval_digest].to_s
    authorization = opts[:authorization].to_s
    gh = opts[:gh].to_s
    now = now_time(opts[:now])
    max_age_hours = (opts[:max_staging_age_hours] || DEFAULT_MAX_AGE_HOURS).to_f
    fail!("gh executable is required for promotion validation") if gh.empty?

    modes = channel == "rubygems" ? RUBYGEMS_PROMOTION_MODES : GITHUB_PROMOTION_MODES
    fail!("unknown promotion channel #{channel.inspect}") unless ReleaseApproval::CHANNELS.include?(channel)
    fail!("mode #{mode.inspect} is not valid for channel #{channel}") unless modes.include?(mode)
    fail!("promotion workflow only accepts workflow_dispatch") unless event_name == "workflow_dispatch"
    fail!("promotion must be dispatched from refs/heads/main, got #{ref.inspect}") unless ref == "refs/heads/main"
    fail!("promotion github_sha must be full 40-hex commit") unless github_sha.match?(/\A[0-9a-f]{40}\z/)
    fail!("promotion source_commit must be full 40-hex commit") unless source_commit.match?(/\A[0-9a-f]{40}\z/)
    fail!("promotion version invalid") unless version.match?(VERSION_PATTERN)
    fail!("promotion tag must equal v<version>") unless tag == "v#{version}"
    fail!("promotion repository invalid") unless repository.match?(ReleaseApproval::REPO_PATTERN)
    fail!("promotion repository #{repository.inspect} != canonical #{ReleaseApproval::REPOSITORY}") unless repository == ReleaseApproval::REPOSITORY
    fail!("candidate_run_id required") unless run_id.match?(/\A\d+\z/)
    fail!("candidate_artifact_name required") unless artifact_name.match?(/\Arelease-candidate-\d+-\d+\z/)
    fail!("approval_digest must be a 64-hex SHA256") unless digest.match?(/\A[0-9a-f]{64}\z/)
    fail!("publication modes require explicit authorization") if mode != "dry-run" && authorization.empty?
    unless authorization.empty?
      action = channel == "rubygems" ? ReleaseApproval::RUBYGEMS_AUTHORIZATION_PREFIX : ReleaseApproval::GITHUB_AUTHORIZATION_PREFIX
      expected = "#{action} #{tag} #{source_commit} #{digest}"
      fail!("authorization mismatch: expected #{expected.inspect} for channel/action #{channel}") unless authorization == expected
    end

    inputs = ReleaseBuild.validate_common_inputs(
      repo: repo, version: version, tag: tag, source_commit: source_commit,
      require_tag: false
    )
    pins = inputs["pins"]
    repo_tree = M3Readiness.source_tree_digest(repo)
    validate_main_ancestry!(repo, source_commit, opts[:main_ref])

    run = gh_get_run(gh, repository, run_id)
    path = run["path"].to_s
    fail!("candidate run #{run_id} is not from release-candidate.yml (path=#{path.inspect})") unless path == ".github/workflows/release-candidate.yml"
    fail!("candidate run #{run_id} event #{run['event'].inspect} != workflow_dispatch") unless run["event"] == "workflow_dispatch"
    unless run["status"] == "completed" && run["conclusion"] == "success"
      fail!("candidate run #{run_id} must be completed and successful (status #{run['status'].inspect}, conclusion #{run['conclusion'].inspect})")
    end
    unless run["head_sha"] == source_commit
      fail!("candidate run head_sha #{run['head_sha'].inspect} != source_commit #{source_commit}")
    end
    unless run["head_branch"] == "main"
      fail!("candidate run must be from main, got #{run['head_branch'].inspect}")
    end
    created_raw = run["created_at"] || run["updated_at"]
    fail!("candidate run #{run_id} missing created_at") unless created_raw.is_a?(String)
    created = ReleaseApproval.parse_time(created_raw, "candidate run created_at")
    age_hours = (now - created) / 3600.0
    fail!("candidate run is stale/future-dated: age #{age_hours.round(2)}h exceeds #{max_age_hours}h") if age_hours > max_age_hours || age_hours < -0.1

    artifacts = gh_list_run_artifacts(gh, repository, run_id)
    matches = artifacts.select { |a| a.is_a?(Hash) && a["name"] == artifact_name }
    fail!("candidate artifact #{artifact_name} not found uniquely in run #{run_id}") unless matches.size == 1
    artifact = matches[0]
    fail!("candidate artifact #{artifact_name} is expired") if artifact["expired"] == true
    if artifact["created_at"]
      art_age = (now - ReleaseApproval.parse_time(artifact["created_at"], "artifact created_at")) / 3600.0
      fail!("candidate artifact #{artifact_name} is stale/future-dated (age #{art_age.round(2)}h)") if art_age > max_age_hours || art_age < -0.1
    end
    artifact_id = artifact["id"].to_s
    fail!("candidate artifact #{artifact_name} id invalid") unless artifact_id.match?(/\A\d+\z/)

    tag_ref = gh_get_ref(gh, repository, tag)
    release = gh_find_release(gh, repository, tag)
    warnings = []
    unless tag_ref.nil?
      obj = tag_ref["object"] || {}
      fail!("existing tag #{tag} is lightweight; refusing to move or reuse") unless obj["type"] == "tag"
      tag_obj = gh_get_tag_object(gh, repository, obj["sha"].to_s)
      fail!("existing tag #{tag} object not found") unless tag_obj.is_a?(Hash)
      fail!("existing tag object name mismatch") unless tag_obj["tag"] == tag
      target = tag_obj["object"] || {}
      unless target["type"] == "commit" && target["sha"] == source_commit
        fail!("existing tag #{tag} does not point at source commit #{source_commit}")
      end
      warnings << "existing-matching-annotated-tag-will-be-reused"
    end
    if channel == "rubygems"
      if release.nil?
        fail!("published GitHub release #{tag} is required for RubyGems promotion")
      end
      unless release["draft"] == false
        fail!("GitHub release #{tag} is still a draft; final publication is required before RubyGems promotion")
      end
      unless tag_ref
        fail!("published GitHub release #{tag} has no matching annotated tag")
      end
      unless release["name"] == "aot_mcp #{tag}"
        fail!("published GitHub release name mismatch")
      end
      warnings << "published-github-release-required-by-rubygems-channel"
    else
      unless release.nil?
        fail!("published release #{tag} already exists; refusing to overwrite") unless release["draft"] == true
        fail!("draft release exists without an existing tag; refusing ambiguous state") if tag_ref.nil?
        warnings << "existing-draft-release-may-be-resumed"
      end
    end

    {
      "schema" => SCHEMA_PROMOTION_VALIDATION,
      "result" => "PASS",
      "channel" => channel,
      "mode" => mode,
      "version" => version,
      "tag" => tag,
      "source_commit" => source_commit,
      "source_tree_sha256" => repo_tree,
      "repository" => repository,
      "pins" => pins,
      "candidate_run_id" => run_id,
      "candidate_artifact_name" => artifact_name,
      "candidate_artifact_id" => artifact_id,
      "approval_digest" => digest,
      "metadata_validated" => true,
      "package_verification_required" => "verify-staging",
      "warnings" => warnings.uniq,
      "validated_at" => ReleaseApproval.format_time(now)
    }
  end

  # ---------------------------------------------------------------------
  # GitHub draft promotion
  # ---------------------------------------------------------------------

  def expected_authorization_text(package, channel)
    if channel == "rubygems"
      ReleaseApproval.rubygems_authorization(package["tag"], package["source_git_commit"], package["approval_digest"])
    else
      ReleaseApproval.github_authorization(package["tag"], package["source_git_commit"], package["approval_digest"])
    end
  end

  def verify_tag_object!(gh, repository, tag, source_commit)
    ref = gh_get_ref(gh, repository, tag)
    fail!("tag ref #{tag} is missing") if ref.nil?
    obj = ref["object"] || {}
    fail!("tag #{tag} is lightweight; annotated tag required") unless obj["type"] == "tag"
    tag_obj = gh_get_tag_object(gh, repository, obj["sha"].to_s)
    fail!("tag object for #{tag} not found") unless tag_obj.is_a?(Hash)
    fail!("annotated tag object name mismatch for #{tag}") unless tag_obj["tag"] == tag
    target = tag_obj["object"] || {}
    unless target["type"] == "commit" && target["sha"] == source_commit
      fail!("annotated tag #{tag} points at #{target['sha'].inspect}, expected #{source_commit}")
    end
    obj["sha"]
  end

  def ensure_annotated_tag!(gh, repository, tag, source_commit, now)
    ref = gh_get_ref(gh, repository, tag)
    if ref
      tag_sha = verify_tag_object!(gh, repository, tag, source_commit)
      return { "sha" => tag_sha, "action" => "reused" }
    end
    tag_obj = gh_create_tag_object(gh, repository, tag, source_commit, now)
    tag_sha = tag_obj["sha"]
    begin
      gh_create_ref(gh, repository, "refs/tags/#{tag}", tag_sha)
    rescue Error
      ref = gh_get_ref(gh, repository, tag)
      fail!("tag ref creation conflicted but tag ref is missing") if ref.nil?
      unless (ref["object"] || {})["sha"] == tag_sha
        fail!("tag ref creation conflicted with a different tag object")
      end
    end
    { "sha" => tag_sha, "action" => "created" }
  end

  def package_notes_text(staging, package)
    path = File.join(File.expand_path(staging), "github", "RELEASE_NOTES.md")
    fail!("staged RELEASE_NOTES.md absent") unless File.file?(path)
    fail!("staged RELEASE_NOTES.md digest mismatch") unless sha256_file(path) == package.dig("release_notes", "sha256")
    File.read(path)
  end

  def publish_draft!(opts)
    staging = File.expand_path(opts.fetch(:staging))
    repo = File.expand_path(opts.fetch(:repo))
    version = opts.fetch(:version).to_s
    tag = opts.fetch(:tag).to_s
    source_commit = opts.fetch(:source_commit).to_s
    repository = opts.fetch(:repository).to_s
    run_id = opts.fetch(:candidate_run_id).to_s
    artifact_name = opts.fetch(:candidate_artifact_name).to_s
    expected_digest = opts.fetch(:approval_digest).to_s
    authorization = opts[:authorization].to_s
    gh = (opts[:gh] || "gh").to_s
    now = now_time(opts[:now])
    execute = opts[:execute] == true
    max_age_hours = (opts[:max_age_hours] || DEFAULT_MAX_AGE_HOURS).to_f

    package, digest = verify_staging!(
      staging: staging, repo: repo, repository: repository, version: version,
      tag: tag, source_commit: source_commit,
      require_publication_eligible: true,
      expected_approval_digest: expected_digest,
      expected_run_id: run_id, expected_artifact_name: artifact_name,
      expected_channel: "github-release", authorization: authorization,
      now: opts[:now], max_age_hours: max_age_hours, main_ref: opts[:main_ref]
    )
    unless execute
      puts "release-candidate: PASS (dry-run; verified publication-eligible staging #{artifact_name} approval_digest=#{digest} for #{tag} @ #{source_commit[0, 12]}; no GitHub write performed)"
      return {
        "schema" => SCHEMA_DRAFT_RESULT, "result" => "PASS", "mode" => "dry-run",
        "version" => version, "tag" => tag, "approval_digest" => digest,
        "release_draft" => true, "final_published" => false, "executed" => false
      }
    end
    fail!("gh executable is required") if gh.empty?
    notes_text = package_notes_text(staging, package)
    release_name = "aot_mcp #{tag}"

    existing_release = gh_find_release(gh, repository, tag)
    tag_ref = gh_get_ref(gh, repository, tag)
    if existing_release
      fail!("existing published release for #{tag}; refusing to overwrite") unless existing_release["draft"] == true
      fail!("existing draft tag_name mismatch") unless existing_release["tag_name"] == tag
      fail!("existing draft name mismatch; refusing to overwrite") unless existing_release["name"] == release_name
      fail!("existing draft release notes differ; refusing to overwrite") unless existing_release["body"].to_s == notes_text
      fail!("existing draft release has no matching annotated tag; refusing ambiguous state") if tag_ref.nil?
      release_action = "resumed"
    else
      release_action = "created"
    end

    tag_info = ensure_annotated_tag!(gh, repository, tag, source_commit, now)
    tag_sha = tag_info["sha"]

    release = existing_release
    if release.nil?
      release = gh_create_release(gh, repository, tag, source_commit, release_name, notes_text)
      fail!("created release is not a draft") unless release.is_a?(Hash) && release["draft"] == true
    end
    release_id = release["id"]
    fail!("release id missing") unless release_id
    github_channel = package["channels"]["github-release"]
    expected_assets = github_channel["release_assets"].to_h { |a| [a["name"], a] }
    all_expected = expected_assets.keys.sort

    existing_assets = gh_list_release_assets(gh, repository, release_id)
    existing_by_name = existing_assets.to_h { |a| [a["name"], a] }
    unknown = existing_by_name.keys.compact.sort - all_expected
    fail!("draft release has unexpected asset(s): #{unknown.inspect}") unless unknown.empty?
    existing_by_name.each do |name, asset|
      meta = expected_assets[name]
      fail!("draft asset #{name} not in approved asset set") if meta.nil?
      check_asset_meta!(asset, expected_name: name, expected_size: meta["bytes"], expected_sha: meta["sha256"], label: "existing draft")
    end

    uploaded = []
    all_expected.each do |name|
      next if existing_by_name.key?(name)
      meta = expected_assets[name]
      path = File.join(staging, meta["path"])
      fail!("staged asset #{meta['path']} absent") unless File.file?(path)
      unless File.size(path) == meta["bytes"] && sha256_file(path) == meta["sha256"]
        fail!("staged bytes changed before upload for #{name}")
      end
      asset = gh_upload_asset(gh, repository, release_id, name, path)
      check_asset_meta!(asset, expected_name: name, expected_size: meta["bytes"], expected_sha: meta["sha256"], label: "uploaded")
      uploaded << name
    end

    final_assets = gh_list_release_assets(gh, repository, release_id)
    final_by_name = final_assets.to_h { |a| [a["name"], a] }
    fail!("final draft asset set #{final_by_name.keys.sort.inspect} != expected #{all_expected.inspect}") unless final_by_name.keys.sort == all_expected
    downloaded_dir = File.join(Dir.mktmpdir("release-draft-download-", Dir.tmpdir), "assets")
    FileUtils.mkdir_p(downloaded_dir)
    all_expected.each do |name|
      meta = expected_assets[name]
      asset = final_by_name[name]
      check_asset_meta!(asset, expected_name: name, expected_size: meta["bytes"], expected_sha: meta["sha256"], label: "final draft")
      data = gh_download_asset(gh, repository, asset["id"])
      fail!("downloaded draft asset #{name} size mismatch") unless data.bytesize == meta["bytes"]
      fail!("downloaded draft asset #{name} digest mismatch") unless Digest::SHA256.hexdigest(data) == meta["sha256"]
      File.binwrite(File.join(downloaded_dir, name), data)
    end
    checksums = File.binread(File.join(downloaded_dir, "SHA256SUMS"))
    expected_checksums = File.binread(File.join(staging, "github", "SHA256SUMS"))
    fail!("downloaded SHA256SUMS differs from approved staging") unless checksums == expected_checksums
    FileUtils.rm_rf(File.dirname(downloaded_dir))

    result = {
      "schema" => SCHEMA_DRAFT_RESULT,
      "result" => "PASS",
      "mode" => "execute",
      "version" => version,
      "tag" => tag,
      "source_git_commit" => source_commit,
      "tag_object_sha256" => tag_sha,
      "tag_action" => tag_info["action"],
      "release_id" => release_id,
      "release_action" => release_action,
      "release_draft" => true,
      "release_url" => release["html_url"],
      "approval_digest" => digest,
      "assets" => all_expected.to_h do |name|
        [name, { "id" => final_by_name[name]["id"], "size" => final_by_name[name]["size"], "sha256" => expected_assets[name]["sha256"] }]
      end,
      "uploaded_assets" => uploaded,
      "downloaded_bytes_verified" => true,
      "final_published" => false,
      "published_at" => ReleaseApproval.format_time(now)
    }
    write_json(opts[:output], result) if opts[:output]
    puts "release-candidate: PASS (draft release #{tag} id=#{release_id} tag_action=#{tag_info['action']} release_action=#{release_action}; final publication remains a separate maintainer approval)"
    result
  end

  # ---------------------------------------------------------------------
  # verify-release
  # ---------------------------------------------------------------------

  def verify_release!(opts)
    staging = File.expand_path(opts.fetch(:staging))
    version = opts.fetch(:version).to_s
    tag = opts.fetch(:tag).to_s
    source_commit = opts.fetch(:source_commit).to_s
    repository = opts.fetch(:repository).to_s
    expect = opts.fetch(:expect).to_s
    download_dir = File.expand_path(opts.fetch(:download_dir))
    gh = (opts[:gh] || "gh").to_s
    repo = File.expand_path(opts.fetch(:repo))
    now = now_time(opts[:now])
    fail!("expect must be draft or published") unless %w[draft published].include?(expect)
    package, digest = verify_staging!(
      staging: staging, repo: repo, repository: repository, version: version,
      tag: tag, source_commit: source_commit,
      require_publication_eligible: true,
      expected_approval_digest: opts[:approval_digest],
      expected_run_id: opts[:candidate_run_id],
      expected_artifact_name: opts[:candidate_artifact_name],
      expected_channel: "github-release",
      now: opts[:now],
      max_age_hours: opts[:max_age_hours] ? opts[:max_age_hours].to_f : nil,
      require_source_binding: true,
      main_ref: opts[:main_ref]
    )
    tag_sha = verify_tag_object!(gh, repository, tag, source_commit)
    release = gh_find_release(gh, repository, tag)
    fail!("release missing for tag #{tag}") if release.nil?
    expected_draft = expect == "draft"
    fail!("release draft state #{release['draft'].inspect} != expected #{expect}") unless release["draft"] == expected_draft
    fail!("release tag_name mismatch") unless release["tag_name"] == tag
    fail!("release name mismatch") unless release["name"] == "aot_mcp #{tag}"
    notes_sha = ReleaseApproval.sha256_hex(release["body"].to_s)
    fail!("release notes body hash mismatch") unless notes_sha == package.dig("release_notes", "sha256")
    assets = package["channels"]["github-release"]["release_assets"].to_h { |a| [a["name"], a] }
    gh_assets = gh_list_release_assets(gh, repository, release["id"])
    by_name = gh_assets.to_h { |a| [a["name"], a] }
    fail!("release asset set mismatch") unless by_name.keys.sort == assets.keys.sort
    assets.each do |name, meta|
      check_asset_meta!(by_name[name], expected_name: name, expected_size: meta["bytes"], expected_sha: meta["sha256"], label: "release")
    end
    fail!("download dir #{download_dir} missing") unless File.directory?(download_dir)
    downloaded = Dir.children(download_dir).sort
    fail!("downloaded asset files differ from expected set: #{downloaded.inspect}") unless downloaded == assets.keys.sort
    assets.each do |name, meta|
      path = File.join(download_dir, name)
      fail!("downloaded #{name} is not a regular file") unless File.file?(path) && !File.symlink?(path)
      fail!("downloaded #{name} size mismatch") unless File.size(path) == meta["bytes"]
      fail!("downloaded #{name} sha256 mismatch") unless sha256_file(path) == meta["sha256"]
    end
    staged_checksums = File.binread(File.join(staging, "github", "SHA256SUMS"))
    fail!("downloaded SHA256SUMS differs from approval package") unless File.binread(File.join(download_dir, "SHA256SUMS")) == staged_checksums
    result = {
      "schema" => SCHEMA_RELEASE_VERIFICATION,
      "result" => "PASS",
      "version" => version,
      "tag" => tag,
      "source_git_commit" => source_commit,
      "tag_object_sha256" => tag_sha,
      "release_id" => release["id"],
      "release_state" => expect,
      "release_url" => release["html_url"],
      "approval_digest" => digest,
      "assets_verified" => assets.keys.sort,
      "verification_scope" => "annotated tag target, release notes/body, asset metadata/digests, downloaded bytes and SHA256SUMS",
      "smoke_surfaces" => "NOT RUN by verify-release; run documented post-publication smoke separately",
      "verified_at" => ReleaseApproval.format_time(now)
    }
    write_json(opts[:output], result) if opts[:output]
    result
  end

  # ---------------------------------------------------------------------
  # RubyGems publication (after published matching GitHub release)
  # ---------------------------------------------------------------------

  def fetch_rubygems_versions!(url:, snapshot_path: nil)
    raw = if snapshot_path && !snapshot_path.to_s.empty?
            File.read(snapshot_path)
          else
            uri = URI(url)
            http = Net::HTTP.new(uri.host, uri.port)
            http.use_ssl = uri.scheme == "https"
            http.open_timeout = 15
            http.read_timeout = 30
            response = http.get(uri.request_uri)
            fail!("RubyGems versions API returned HTTP #{response.code}") unless response.is_a?(Net::HTTPSuccess)
            response.body
          end
    doc = JSON.parse(raw)
    fail!("RubyGems versions API response is not an array") unless doc.is_a?(Array)
    doc
  rescue JSON::ParserError => e
    fail!("RubyGems versions API returned invalid JSON: #{e.message.lines.first&.strip}")
  rescue StandardError => e
    raise if e.is_a?(Error)
    fail!("RubyGems versions API lookup failed: #{e.class}: #{e.message}")
  end

  def verify_published_github_release!(gh, repository, package, staging)
    tag = package["tag"]
    source_commit = package["source_git_commit"]
    verify_tag_object!(gh, repository, tag, source_commit)
    release = gh_find_release(gh, repository, tag)
    fail!("GitHub release #{tag} missing; publish the approved GitHub draft release before RubyGems publication") if release.nil?
    fail!("GitHub release #{tag} is still a draft; final publication disposition must happen before RubyGems publication") unless release["draft"] == false
    fail!("published GitHub release tag_name mismatch") unless release["tag_name"] == tag
    fail!("published GitHub release name mismatch") unless release["name"] == "aot_mcp #{tag}"
    notes_text = File.read(File.join(File.expand_path(staging), "github", "RELEASE_NOTES.md"))
    fail!("published GitHub release notes differ from approved package") unless release["body"].to_s == notes_text
    assets = package["channels"]["github-release"]["release_assets"].to_h { |a| [a["name"], a] }
    actual = gh_list_release_assets(gh, repository, release["id"])
    by_name = actual.to_h { |a| [a["name"], a] }
    fail!("published GitHub release asset set mismatch") unless by_name.keys.sort == assets.keys.sort
    assets.each do |name, meta|
      check_asset_meta!(by_name[name], expected_name: name, expected_size: meta["bytes"], expected_sha: meta["sha256"], label: "published GitHub release")
    end
    true
  end

  def rubygems_publish!(opts)
    staging = File.expand_path(opts.fetch(:staging))
    repo = File.expand_path(opts.fetch(:repo))
    version = opts.fetch(:version).to_s
    tag = opts.fetch(:tag).to_s
    source_commit = opts.fetch(:source_commit).to_s
    repository = opts.fetch(:repository).to_s
    run_id = opts.fetch(:candidate_run_id).to_s
    artifact_name = opts.fetch(:candidate_artifact_name).to_s
    expected_digest = opts.fetch(:approval_digest).to_s
    authorization = opts[:authorization].to_s
    gh = (opts[:gh] || "gh").to_s
    execute = opts[:execute] == true
    now = now_time(opts[:now])
    max_age_hours = (opts[:max_age_hours] || DEFAULT_MAX_AGE_HOURS).to_f

    package, digest = verify_staging!(
      staging: staging, repo: repo, repository: repository, version: version,
      tag: tag, source_commit: source_commit,
      require_publication_eligible: true,
      expected_approval_digest: expected_digest,
      expected_run_id: run_id, expected_artifact_name: artifact_name,
      expected_channel: "rubygems", authorization: authorization,
      now: opts[:now], max_age_hours: max_age_hours, main_ref: opts[:main_ref]
    )
    gem_doc = package.dig("channels", "rubygems", "gem")
    gem_path = File.join(staging, gem_doc["path"])
    unless execute
      puts "release-candidate: PASS (dry-run; verified publication-eligible RubyGems staging #{artifact_name} approval_digest=#{digest} gem=#{gem_doc['name']} sha256=#{gem_doc['sha256']}; no upload performed)"
      return {
        "schema" => SCHEMA_RUBYGEMS_RESULT, "result" => "PASS", "mode" => "dry-run",
        "version" => version, "tag" => tag, "approval_digest" => digest,
        "gem" => gem_doc, "executed" => false
      }
    end
    fail!("gh executable is required") if gh.empty?
    verify_published_github_release!(gh, repository, package, staging)

    versions = fetch_rubygems_versions!(
      url: opts[:rubygems_api_url] || "https://rubygems.org/api/v1/versions/aot_mcp.json",
      snapshot_path: opts[:rubygems_versions_json]
    )
    existing = versions.find { |entry| entry.is_a?(Hash) && entry["number"].to_s == version }
    action = "pushed"
    if existing
      published_sha = existing["sha"].to_s.downcase
      unless published_sha == gem_doc["sha256"]
        fail!("RubyGems #{version} already exists with sha256 #{published_sha.inspect} != approved #{gem_doc['sha256']}; refusing overwrite/yank/republish")
      end
      action = "already-published-exact"
    else
      push_result = GemRelease.push_exact(
        gem_path: gem_path, gem_sha256: gem_doc["sha256"], gem_bin: opts[:gem_bin]
      )
      fail!("pushed gem digest mismatch") unless push_result["sha256"] == gem_doc["sha256"]
    end
    result = {
      "schema" => SCHEMA_RUBYGEMS_RESULT,
      "result" => "PASS",
      "mode" => "execute",
      "action" => action,
      "version" => version,
      "tag" => tag,
      "source_git_commit" => source_commit,
      "publish_host" => "https://rubygems.org",
      "gem" => gem_doc,
      "approval_digest" => digest,
      "authorization_channel" => "rubygems",
      "github_release_verified_published" => true,
      "overwrite_attempted" => false,
      "published_at" => ReleaseApproval.format_time(now)
    }
    write_json(opts[:output], result) if opts[:output]
    puts "release-candidate: PASS (RubyGems #{action} exact #{gem_doc['name']} sha256=#{gem_doc['sha256']}; no yank/overwrite/auto-republish)"
    result
  end

  # ---------------------------------------------------------------------
  # CLI
  # ---------------------------------------------------------------------

  def parse_cli(argv)
    command = argv.shift
    opts = {
      mode: nil, candidate_override: false, artifact_id: [],
      verification_record: [], execute: false
    }
    flags = {
      "--execute" => :execute,
      "--candidate-override" => :candidate_override,
      "--require-publication-eligible" => :require_publication_eligible,
      "--require-tag" => :require_tag
    }
    value_flags = %w[
      --repo --version --tag --source-commit --mode --ref --event-name
      --github-sha --repository --main-ref --gh --token-env --output --now
      --max-staging-age-hours --max-age-hours --out --run-id --run-attempt
      --run-url --native-staging --gem-staging --verification-record
      --artifact-id --artifact-list-json --recorded-at --retention-days
      --staging --approval-digest --candidate-run-id --candidate-artifact-name
      --authorization --channel --native-artifact-id --gem-artifact-id
      --expect --download-dir --rubygems-api-url --rubygems-versions-json
      --gem-bin --native-artifact-name --gem-artifact-name --staging-run-id
      --staging-artifact-name
    ]
    i = 0
    while i < argv.length
      arg = argv[i]
      if flags.key?(arg)
        opts[flags[arg]] = true
        i += 1
      elsif value_flags.include?(arg)
        value = argv[i + 1]
        raise ArgumentError, "#{arg} requires a value" if value.nil? || value.start_with?("--")
        key = arg.sub(/\A--/, "").tr("-", "_").to_sym
        if %i[verification_record artifact_id].include?(key)
          opts[key] << value
        else
          opts[key] = value
        end
        i += 2
      else
        raise ArgumentError, "unknown argument #{arg}"
      end
    end
    [command, opts]
  end

  def required_options!(opts, keys)
    missing = keys.reject { |k| opts[k].is_a?(String) && !opts[k].empty? }
    fail!("missing required option(s): #{missing.map { |k| "--#{k.to_s.tr('_', '-')}" }.join(', ')}") unless missing.empty?
  end

  def run_cli(argv)
    command, opts = parse_cli(argv.dup)
    result = case command
    when "validate"
      required_options!(opts, %i[repo version tag source_commit ref event_name github_sha])
      doc = validate_candidate!(opts)
      write_json(opts[:output], doc) if opts[:output]
      puts "release-candidate: PASS (candidate preflight #{doc['tag']} @ #{doc['source_commit'][0, 12]} publication_eligible=#{doc['publication_eligible']})"
      doc
    when "stage"
      required_options!(opts, %i[repo version tag source_commit run_id run_attempt repository ref event_name github_sha native_staging gem_staging out])
      raise ArgumentError, "--verification-record is required" if opts[:verification_record].empty?
      result = stage_candidate!(opts)
      write_json(opts[:output], result) if opts[:output]
      puts "release-candidate: PASS (staged candidate #{result['candidate_artifact_name']} approval_digest=#{result['approval_digest']} publication_eligible=#{result['publication_eligible']})"
      result
    when "verify-staging"
      required_options!(opts, %i[staging repo version tag source_commit])
      package, digest = verify_staging!(
        staging: opts[:staging], repo: opts[:repo], repository: opts[:repository],
        version: opts[:version], tag: opts[:tag], source_commit: opts[:source_commit],
        require_publication_eligible: opts[:require_publication_eligible] == true,
        expected_approval_digest: opts[:approval_digest],
        expected_run_id: opts[:candidate_run_id] || opts[:staging_run_id],
        expected_artifact_name: opts[:candidate_artifact_name] || opts[:staging_artifact_name],
        expected_channel: opts[:channel], authorization: opts[:authorization],
        now: opts[:now],
        max_age_hours: opts[:max_age_hours] || opts[:max_staging_age_hours] ? (opts[:max_age_hours] || opts[:max_staging_age_hours]).to_f : nil,
        main_ref: opts[:main_ref]
      )
      doc = {
        "schema" => "aot_mcp-release-staging-verification/1",
        "result" => "PASS",
        "approval_digest" => digest,
        "publication_eligible" => package["publication_eligible"],
        "version" => package["version"],
        "tag" => package["tag"],
        "source_git_commit" => package["source_git_commit"]
      }
      write_json(opts[:output], doc) if opts[:output]
      puts "release-candidate: PASS (verified staging #{package['tag']} approval_digest=#{digest} publication_eligible=#{package['publication_eligible']})"
      doc
    when "validate-promotion"
      required_options!(opts, %i[repo version tag source_commit mode channel candidate_run_id candidate_artifact_name approval_digest ref event_name github_sha repository])
      doc = validate_promotion!(opts)
      write_json(opts[:output], doc) if opts[:output]
      puts "release-candidate: PASS (promotion preflight #{doc['channel']} #{doc['mode']} #{doc['tag']} artifact_id=#{doc['candidate_artifact_id']})"
      doc
    when "publish-draft"
      required_options!(opts, %i[staging repo version tag source_commit repository candidate_run_id candidate_artifact_name approval_digest authorization])
      publish_draft!(opts)
    when "verify-release"
      required_options!(opts, %i[staging repo version tag source_commit repository expect download_dir])
      doc = verify_release!(opts)
      puts "release-candidate: PASS (verified #{opts[:expect]} release #{doc['tag']} #{doc['assets_verified'].size} assets approval_digest=#{doc['approval_digest']})"
      doc
    when "rubygems-publish"
      required_options!(opts, %i[staging repo version tag source_commit repository candidate_run_id candidate_artifact_name approval_digest authorization])
      rubygems_publish!(opts)
    else
      raise ArgumentError, "unknown command #{command.inspect}"
    end
    result
  rescue ArgumentError => e
    warn "release-candidate: FAIL - #{e.message}"
    2
  rescue Error, ReleaseApproval::Error, ReleaseBuild::Error, ReleasePromote::Error,
         ReleasePublish::Error, GemRelease::Error, GemPackage::Error,
         M3Readiness::Error, DistCandidate::Error, SystemCallError => e
    warn "release-candidate: FAIL - #{e.message}"
    1
  end
end

if __FILE__ == $PROGRAM_NAME
  code = ReleaseCandidate.run_cli(ARGV.dup)
  exit(code.is_a?(Integer) ? code : 0)
end
