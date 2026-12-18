# frozen_string_literal: true

# Tests des fonctions pures de l'orchestrateur desktop sentry_resolve.rb.
# Run: ruby .github/scripts/test/sentry_resolve_test.rb

require 'minitest/autorun'
require_relative '../sentry_resolve'

def commit(id, message, timestamp = '2026-12-02T10:00:00+01:00')
  { 'id' => id, 'message' => message, 'timestamp' => timestamp }
end

describe 'tag_kind' do
  it 'stable = tag nu' do
    _(tag_kind('6.0.0')).must_equal :stable
  end

  it 'rc = suffixe -rc.N (paire same-SHA de beta, skip)' do
    _(tag_kind('6.0.0-rc.1')).must_equal :rc
  end

  it 'alpha et beta = prereleases utilisateurs (resolve)' do
    _(tag_kind('6.0.0-alpha.1')).must_equal :prerelease
    _(tag_kind('6.0.0-beta.14')).must_equal :prerelease
  end
end

describe 'parse_commit_blocks (le vrai parser, pas une copie)' do
  it 'decoupe les blocs par separateurs et garde lordre oldest-first' do
    raw = (["sha_a\x1f2026-12-02T10:00:00+01:00\x1fmessage A\x1e", "sha_b\x1f2026-12-02T11:00:00+01:00\x1fmessage B\x1e"].join)
    blocks = parse_commit_blocks(raw)
    _(blocks.map { |c| c['id'] }).must_equal %w[sha_b sha_a]
    _(blocks.last['message']).must_equal 'message A'
    _(blocks.last['timestamp']).must_equal '2026-12-02T10:00:00+01:00'
  end

  it 'tolere un flux vide' do
    _(parse_commit_blocks('')).must_be_empty
  end
end

describe 'sentry_commits_payload (message + timestamp + repository)' do
  it 'porte le message et le timestamp (resolution server-side sur le message stocke)' do
    commits = [{ 'id' => 'sha1', 'timestamp' => '2026-12-02T10:00:00+01:00', 'message' => 'fix: x (fixes DESKTOP-A1B2)' }]
    _(sentry_commits_payload(commits)).must_equal [
      { 'id' => 'sha1', 'message' => 'fix: x (fixes DESKTOP-A1B2)', 'timestamp' => '2026-12-02T10:00:00+01:00', 'repository' => SENTRY_REPOSITORY }
    ]
  end
end

# Stub: simulated Sentry outage (GET/POST/PUT failing).
def process_sentry_for_release(_tag, _commits)
  raise StandardError, 'stub sentry outage'
end

describe 'sentry_leg_report (containment)' do
  it 'sentry leg failing returns a WARN line (Redmine leg unaffected)' do
    _(sentry_leg_report('1.2.3', []).first).must_match(/WARN sentry publish failed.*stub sentry outage/)
  end
end

describe 'commit_ref_report (lignes du rapport)' do
  it 'warns cross-project (org-scoped, definitif) et numeric issue refs (non resolues server-side)' do
    merged = { short_ids: [], issue_ids: %w[333333], cross_short_ids: %w[WEBAPP-C3D4], redmine_ids: [], placeholders: [] }
    lines = commit_ref_report(merged, 'kChat@6.0.0')
    _(lines.grep(/cross-project WEBAPP-C3D4/).first).must_match(/will be resolved in kChat@6.0.0 .*org-scoped/)
    _(lines.grep(/numeric issue ref 333333/).first).must_match(/short IDs only/)
  end
end

describe 'refs des commits (aggregate_commit_refs)' do
  it 'dedup multi-commits: refs propres, cross, redmine, placeholder' do
    c1 = aggregate_commit_refs(commit('a', 'Fixes DESKTOP-A1B2 Fixes RM-111111'))
    c2 = aggregate_commit_refs(commit('b', "Fixes WEBAPP-C3D4 Fixes DESKTOP-A1B2 (WEBAPP-XXX)\nhttps://sentry-kchat.infomaniak.com/organizations/sentry/issues/333333/"))
    _(c1[:short_ids]).must_equal %w[DESKTOP-A1B2]
    _(c1[:redmine_ids]).must_equal %w[111111]
    _(c2[:cross_short_ids]).must_equal %w[WEBAPP-C3D4]
    _(c2[:placeholders]).must_equal %w[WEBAPP-XXX]
    _(c2[:issue_ids]).must_equal %w[333333]
  end
end

# Redmine write stubs: RM-111111 fails (transient 5xx), the others succeed.
def redmine_request(issue_id, _body)
  raise StandardError, 'stub redmine 5xx' if issue_id == '111111'

  true
end

describe 'handle_stable_redmine (refs des commits, garde absente)' do
  it 'returns true (WARN signal) when a ticket fails, and still processes the next one' do
    commits = [{ 'id' => 'a', 'message' => 'Fixes RM-111111 and RM-222222' }]
    _(handle_stable_redmine(commits, '1.2.3')).must_equal true
  end

  it 'returns false when every ticket is processed' do
    commits = [{ 'id' => 'a', 'message' => 'Fixes RM-222222' }]
    _(handle_stable_redmine(commits, '1.2.3')).must_equal false
  end

  it 'no-ops on an empty ref set' do
    _(handle_stable_redmine([{ 'id' => 'a', 'message' => 'no refs here' }], '1.2.3')).must_equal false
  end
end
