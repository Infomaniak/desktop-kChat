# frozen_string_literal: true

require 'json'
require 'net/http'
require 'open3'
require 'time'

require_relative 'sentry_refs'
require_relative 'sentry_api'

# Sentry + Redmine resolution at desktop release time (GitHub Actions).
# Commit-based: "fixes <REF>" lives in the commit messages, the hook computes
# the tag range locally (no GitLab API at all: hosted runners cannot reach
# gitlab.infomaniak.ch), publishes the commits to Sentry, bookkeeps Redmine.
# Fail-open everywhere; Redmine on stable only; rc tags skip (duplicated
# ranges, see webapp convention).

# Single source of truth lives in SentryRefs (extraction and writes aligned).
REDMINE_DOMAIN = SentryRefs::REDMINE_DOMAIN
REDMINE_API_KEY = ENV['REDMINE_API_KEY']
TAG = ENV['GITHUB_REF_NAME'].to_s

def tag_kind(tag)
  return :stable if /\A\d+\.\d+\.\d+\z/.match?(tag)
  return :rc if tag.match?(/\A\d+\.\d+\.\d+-rc\.\d+\z/)

  :prerelease
end

# Previous tag of the chain (parent of the tag commit, nearest reachable tag).
# Array form (no shell): the tag name comes from GITHUB_REF_NAME and must never
# be interpolated into a command string.
def previous_tag_name
  name, = Open3.capture2('git', 'describe', '--tags', '--abbrev=0', "#{TAG}^", err: IO::NULL)
  name = name.strip
  name.empty? ? nil : name
end

def tag_commit_sha(tag)
  sha, = Open3.capture2('git', 'rev-list', '-n', '1', tag, err: IO::NULL)
  sha.strip
end

def commits_between(from_sha, to_sha)
  # %cI = committer date (ISO 8601): sent as the commit timestamp, Sentry uses
  # it for its newest-first sort/cap and last_commit_id.
  output = `git log --format='%H%x1f%cI%x1f%B%x1e' #{from_sha}..#{to_sha}`
  raise "git log #{from_sha}..#{to_sha} failed (#{$?&.exitstatus})" unless $?&.success?

  parse_commit_blocks(output)
end

# Pure (testable): parse the git log stream into commit hashes.
# \x1e (record sep) and \x1f (field sep) as ESCAPES in source, never raw
# bytes: raw control chars are invisible in diffs and die in copy-paste.
def parse_commit_blocks(output)
  output.split("\x1e").map(&:strip).reject(&:empty?).map do |block|
    id, timestamp, message = block.split("\x1f", 3)
    { 'id' => id.to_s.strip, 'timestamp' => timestamp.to_s, 'message' => message.to_s }
  end.reverse
end

# --- Redmine (stable only) ---------------------------------------------------

def redmine_request(issue_id, body)
  uri = URI.parse("https://#{REDMINE_DOMAIN}/issues/#{issue_id}.json")
  request = Net::HTTP::Put.new(uri)
  request.content_type = 'application/json'
  request['X-Redmine-API-Key'] = REDMINE_API_KEY
  request.body = JSON.dump({ 'issue' => body })

  response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: uri.scheme == 'https') do |http|
    http.request(request)
  end
  raise "Redmine PUT issue #{issue_id} => HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
end

def handle_stable_redmine(commits, version)
  # No partial delivery guard here: it needs the GitLab API, unreachable from
  # hosted runners (Net::OpenTimeout, proven 24/11). Degraded to the
  # historical behavior: status 3 + comment, no cross-repo check.
  issue_ids = commits.flat_map { |c| SentryRefs.extract(c['message'].to_s)[:redmine_ids] }.uniq

  failed = false
  issue_ids.each do |issue_id|
    # Fail-open per ticket: a transient Redmine error must not abort the
    # remaining tickets of the batch.
    redmine_request(issue_id, { 'notes' => "fix released in stable version #{version}" })
    redmine_request(issue_id, { 'status_id' => 3 })
    puts "desktop-resolve: Redmine ##{issue_id}: comment + status 3 (#{version})"
  rescue StandardError => e
    puts "desktop-resolve: WARNING Redmine ##{issue_id} not processed (fail-open): #{e.message}"
    failed = true
    next
  end
  failed
end

# Sentry leg, contained: a Sentry outage becomes a WARN line instead of an
# abort, so the Redmine leg below still runs (pinnable via stubs in tests).
def sentry_leg_report(tag, commits)
  process_sentry_for_release(tag, commits)
rescue StandardError => e
  ["[sentry-hook] WARN sentry publish failed (fail-open): #{e.class}: #{e.message}"]
end

# --- Main --------------------------------------------------------------------

# Returns true when the report contains a warning (for kchat_notify on the
# workflow side): [sentry-hook] WARN line, placeholder, cross-project, or
# Redmine per-ticket failures.
def run
  unless sentry_configured?
    puts 'desktop-resolve: SKIP: SENTRY_URL/SENTRY_AUTH_TOKEN not configured'
    return true
  end
  if TAG.empty? || tag_kind(TAG) == :rc
    puts "desktop-resolve: SKIP tag #{TAG.inspect} (empty or -rc: duplicated ranges, see webapp convention)"
    return false
  end

  from_tag = previous_tag_name
  unless from_tag
    puts 'desktop-resolve: SKIP no reachable previous tag (first tag of the chain)'
    return false
  end
  from_sha = tag_commit_sha(from_tag)
  to_sha = tag_commit_sha(TAG)
  if from_sha.empty? || to_sha.empty?
    puts 'desktop-resolve: WARNING tag sha not found'
    return true
  end

  commits = commits_between(from_sha, to_sha)
  puts "desktop-resolve: #{commits.length} commits in range #{from_tag}..#{TAG}"
  # Contained: a Sentry outage (GET/POST/PUT failing) must not skip the
  # Redmine leg below (fail-open per leg; the WARN keeps the signal).
  report = sentry_leg_report(TAG, commits)
  report.each { |line| puts line }
  warned = report.any? { |line| line.include?('WARN') || line.include?('SKIP total') }

  if tag_kind(TAG) == :stable
    if REDMINE_API_KEY.to_s.empty?
      puts 'desktop-resolve: WARNING REDMINE_API_KEY missing, stable Redmine bookkeeping skipped'
      warned = true
    else
      warned = true if handle_stable_redmine(commits, TAG)
    end
  end
  warned
rescue StandardError => e
  puts "desktop-resolve: WARNING phase aborted (fail-open, the release continues): #{e.class}: #{e.message}"
  true
end

if $PROGRAM_NAME == __FILE__
  warned = run
  puts "SENTRY_RESOLVE_RESULT: #{warned ? 'WARN' : 'OK'}"
  exit 0
end
