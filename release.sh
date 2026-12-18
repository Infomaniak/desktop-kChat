#!/bin/bash

# https://download.storage5.infomaniak.com/kchat/kchat-desktop-1.1.1-mac-x64.dmg

# latest=$(git describe --abbrev=0 --tags `git rev-list --tags --skip=1  --max-count=1`)

# Tokens stay out of argv (visible in ps) and shell history: env vars + 0600 curl files.
# Provision without leaving a trace: read -rsp into the var, or source a 0600 env file.
# Never: export TOKEN=... in an interactive shell (history) or env TOKEN=... ./release.sh (argv of env).
set -euo pipefail
: "${GITLAB_PROJECT_ACCESS_TOKEN:?provision GITLAB_PROJECT_ACCESS_TOKEN without history: read -rsp or source a 0600 env file}"
: "${SLACK_API_TOKEN:?provision SLACK_API_TOKEN without history: read -rsp or source a 0600 env file}"
GITLAB_PROJECT_TAG=${1:?usage: release.sh <tag> <milestone> <slack_channel>}
MILESTONE=${2:?missing milestone argument}
SLACK_NOTIFY_CHANNEL=${3:?missing slack channel argument}
[[ $# -eq 3 ]] || { echo "usage: release.sh <tag> <milestone> <slack_channel> (tokens stay in env)" >&2; exit 1; }
[[ "${GITLAB_PROJECT_TAG}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-z]+\.[0-9]+)?$ ]] || { echo "invalid tag '${GITLAB_PROJECT_TAG}' (expected X.Y.Z or X.Y.Z-beta.N)" >&2; exit 1; }

secrets_dir=$(mktemp -d)
trap 'rm -rf "$secrets_dir"' EXIT
gl_token_file="$secrets_dir/gitlab_headers"
sl_token_file="$secrets_dir/slack_token"
printf 'PRIVATE-TOKEN: %s\n' "$GITLAB_PROJECT_ACCESS_TOKEN" > "$gl_token_file"
printf '%s' "$SLACK_API_TOKEN" > "$sl_token_file"
chmod 600 "$gl_token_file" "$sl_token_file"
unset GITLAB_PROJECT_ACCESS_TOKEN SLACK_API_TOKEN

curl --fail-with-body --request POST --header @"$gl_token_file" --data "version=${GITLAB_PROJECT_TAG}" "https://gitlab.infomaniak.ch/api/v4/projects/3236/repository/changelog"
changelog=$(curl --fail-with-body --request GET --header @"$gl_token_file" --data "version=${GITLAB_PROJECT_TAG}" "https://gitlab.infomaniak.ch/api/v4/projects/3236/repository/changelog" | jq -r '.notes')
curl --fail-with-body --request POST --header @"$gl_token_file" --data-urlencode "name=${GITLAB_PROJECT_TAG}" --data-urlencode "tag_name=${GITLAB_PROJECT_TAG}" --data-urlencode "description=${changelog}" --data-urlencode "milestones=${MILESTONE}" "https://gitlab.infomaniak.ch/api/v4/projects/3236/releases"
curl --fail-with-body --request POST --header @"$gl_token_file" --data "name=Mac-x64.dmg&url=https://download.storage5.infomaniak.com/kchat/kchat-desktop-${GITLAB_PROJECT_TAG}-mac-x64.dmg" "https://gitlab.infomaniak.ch/api/v4/projects/3236/releases/${GITLAB_PROJECT_TAG}/assets/links"
curl --fail-with-body --request POST --header @"$gl_token_file" --data "name=Mac-arm64.dmg&url=https://download.storage5.infomaniak.com/kchat/kchat-desktop-${GITLAB_PROJECT_TAG}-mac-arm64.dmg" "https://gitlab.infomaniak.ch/api/v4/projects/3236/releases/${GITLAB_PROJECT_TAG}/assets/links"
curl --fail-with-body --request POST --header @"$gl_token_file" --data "name=Linux-x86_64.AppImage&url=https://download.storage5.infomaniak.com/kchat/kchat-desktop-${GITLAB_PROJECT_TAG}-linux-x86_64.AppImage" "https://gitlab.infomaniak.ch/api/v4/projects/3236/releases/${GITLAB_PROJECT_TAG}/assets/links"
curl --fail-with-body --request POST --header @"$gl_token_file" --data "name=Windows-x86_64.exe&url=https://download.storage5.infomaniak.com/kchat/kchat-desktop-setup-${GITLAB_PROJECT_TAG}-win.exe" "https://gitlab.infomaniak.ch/api/v4/projects/3236/releases/${GITLAB_PROJECT_TAG}/assets/links"

commit_url="https://gitlab.infomaniak.ch/kchat/desktop/-/commit/"
mr_url="https://gitlab.infomaniak.ch/kchat/desktop/-/merge_requests/"

format1=${changelog//kchat\/desktop@/${commit_url}}
format2=${format1//kchat\/desktop!/${mr_url}}

links=$(cat << EOF
Installers: | <https://download.storage5.infomaniak.com/kchat/kchat-desktop-${GITLAB_PROJECT_TAG}-mac-x64.dmg|Mac> | <https://download.storage5.infomaniak.com/kchat/kchat-desktop-${GITLAB_PROJECT_TAG}-mac-arm64.dmg|Mac M1> | <https://download.storage5.infomaniak.com/kchat/kchat-desktop-${GITLAB_PROJECT_TAG}-linux-x86_64.AppImage|Linux AppImage> | <https://download.storage5.infomaniak.com/kchat/kchat-desktop-setup-${GITLAB_PROJECT_TAG}-win.exe|Windows>
EOF
)

slack=$(curl --fail-with-body https://slack.com/api/files.upload -F token="<$sl_token_file" -F initial_comment="${links}" -F channels="${SLACK_NOTIFY_CHANNEL}" -F title="Desktop Release ${GITLAB_PROJECT_TAG}" -F filetype="post" -F content="${format2}")
[[ "$(printf '%s' "$slack" | jq -r '.ok // false')" == "true" ]] || { echo "Slack upload failed:" >&2; printf '%s\n' "$slack" >&2; exit 1; }
echo "OK: ${GITLAB_PROJECT_TAG} released, Slack channel ${SLACK_NOTIFY_CHANNEL} notified"
