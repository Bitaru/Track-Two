#!/bin/bash
# Sourced by release.sh; this file does not publish by itself.

publish_update() {
    local version=${1:-} build=${2:-} part major minor patch
    local max_build=5 existing name candidate_version candidate_build
    local latest_count latest_tag='' latest_asset='' latest_version latest_build
    local head remote_head remote_tag visibility tag image appcast digest_image digest_appcast assets expected status

    command -v gh >/dev/null || fail 'Install and authenticate the GitHub CLI before publishing.'
    [[ $version =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || fail 'Version must be three non-negative integers without leading zeroes.'
    major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]} patch=${BASH_REMATCH[3]}
    for part in "$major" "$minor" "$patch"; do
        [ ${#part} -le 9 ] || fail 'Version components must have at most nine digits.'
    done
    if [ -n "$build" ]; then
        [[ $build =~ ^[1-9][0-9]*$ ]] && [ ${#build} -le 9 ] || fail 'Build must be a positive integer of at most nine digits.'
    fi

    # Version components are bounded above, so arithmetic comparisons are safe.
    version_at_least() {
        local other=$1 a b c
        [[ $other =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || return 1
        a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]} c=${BASH_REMATCH[3]}
        [ ${#a} -le 9 ] && [ ${#b} -le 9 ] && [ ${#c} -le 9 ] || return 1
        [ "$major" -gt "$a" ] || { [ "$major" -eq "$a" ] && { [ "$minor" -gt "$b" ] || { [ "$minor" -eq "$b" ] && [ "$patch" -ge "$c" ]; }; }; }
    }

    visibility=$(gh repo view "$updates_repo" --json visibility --jq .visibility) || fail 'Cannot read update repository visibility.'
    [ "$visibility" = PUBLIC ] || fail 'The update repository must be public before publishing.'
    status=$(git status --porcelain --untracked-files=normal) || fail 'Cannot inspect working tree.'
    [ -z "$status" ] || fail 'Commit all changes before publishing.'
    head=$(git rev-parse --verify HEAD) || fail 'Cannot resolve HEAD.'
    remote_head=$(gh api "repos/$updates_repo/git/ref/heads/main" --jq .object.sha) || fail 'Cannot read remote main.'
    [ "$head" = "$remote_head" ] || fail 'HEAD must match remote main.'

    latest_count=$(gh release list --repo "$updates_repo" --exclude-drafts --exclude-pre-releases --limit 1 --json tagName --jq length) || fail 'Cannot list releases.'
    if [ "$latest_count" -gt 0 ]; then
        latest_tag=$(gh release view --repo "$updates_repo" --json tagName --jq .tagName) || fail 'Cannot read the latest release.'
        latest_asset=$(gh release view "$latest_tag" --repo "$updates_repo" --json assets --jq '[.assets[].name | select(test("^Track-Two-[0-9]+\\.[0-9]+\\.[0-9]+-[1-9][0-9]*\\.dmg$"))] | if length == 1 then .[0] else error("expected one candidate image") end') || fail 'Latest release must have exactly one versioned Track Two disk image.'
        [[ $latest_asset =~ ^Track-Two-([0-9]+\.[0-9]+\.[0-9]+)-([1-9][0-9]*)\.dmg$ ]] || fail 'Invalid latest release image name.'
        latest_version=${BASH_REMATCH[1]} latest_build=${BASH_REMATCH[2]}
        [ ${#latest_build} -le 9 ] || fail 'Latest build number is too large.'
        version_at_least "$latest_version" && [ "$version" != "$latest_version" ] || fail 'Version must exceed the latest release version.'
        max_build=$latest_build
        [ "$max_build" -ge 5 ] || max_build=5
    fi

    for existing in dist/Track-Two-*; do
        [ -d "$existing" ] || continue
        name=${existing##*/}
        [[ $name =~ ^Track-Two-([0-9]+\.[0-9]+\.[0-9]+)-([1-9][0-9]*)$ ]] || fail "Unrecognized candidate directory: $existing"
        candidate_version=${BASH_REMATCH[1]} candidate_build=${BASH_REMATCH[2]}
        [ ${#candidate_build} -le 9 ] || fail "Candidate build number is too large: $existing"
        version_at_least "$candidate_version" || fail "Version is older than or incomparable with candidate: $existing"
        [ "$candidate_build" -le "$max_build" ] || max_build=$candidate_build
    done
    [ "$max_build" -lt 999999999 ] || fail 'No build number available within the supported range.'
    if [ -z "$build" ]; then build=$((max_build + 1)); fi
    [ "$build" -gt "$max_build" ] || fail 'Build must exceed all existing candidate and latest release builds.'

    tag="v$version-$build"
    git show-ref --verify --quiet "refs/tags/$tag" && fail "Local tag already exists: $tag"
    image="dist/Track-Two-$version-$build/Track-Two-$version-$build.dmg"
    appcast="dist/Track-Two-$version-$build/appcast.xml"
    [ -n "${INTERCOM_NOTARY_PROFILE:-}" ] || fail 'INTERCOM_NOTARY_PROFILE is required'
    bash scripts/release.sh build "$version" "$build"
    bash scripts/release.sh notarize "$image"
    [ -s "$image" ] && [ -f "$image" ] && [ ! -L "$image" ] || fail 'Missing final disk image.'
    [ -s "$appcast" ] && [ -f "$appcast" ] && [ ! -L "$appcast" ] || fail 'Missing verified appcast.'
    digest_image=$(shasum -a 256 "$image"); digest_image=${digest_image%% *}
    digest_appcast=$(shasum -a 256 "$appcast"); digest_appcast=${digest_appcast%% *}

    # Creating the ref is atomic and fails if any remote tag already owns the name.
    gh api --method POST "repos/$updates_repo/git/refs" -f "ref=refs/tags/$tag" -f "sha=$head" >/dev/null || fail "Cannot create remote tag $tag; it may already exist."
    gh release create "$tag" "$image" "$appcast" --repo "$updates_repo" --draft --verify-tag --title "Track Two $version ($build)" --notes "Track Two $version ($build)" || fail "Draft creation failed; inspect remote tag $tag before retrying."
    assets=$(gh api --paginate "repos/$updates_repo/releases?per_page=100" --jq \
        ".[] | select(.tag_name == \"$tag\" and .draft and (.prerelease | not)) | [.assets[] | [.name, .state, .digest] | @tsv] | sort | .[]") || fail 'Cannot verify draft assets.'
    expected=$(printf '%s\tuploaded\tsha256:%s\n%s\tuploaded\tsha256:%s\n' "${image##*/}" "$digest_image" 'appcast.xml' "$digest_appcast" | LC_ALL=C sort)
    [ "$assets" = "$expected" ] || fail 'Draft assets do not match the final local files; draft remains unpublished.'

    visibility=$(gh repo view "$updates_repo" --json visibility --jq .visibility) || fail 'Cannot recheck repository visibility.'
    [ "$visibility" = PUBLIC ] || fail 'Repository is no longer public; draft remains unpublished.'
    remote_head=$(gh api "repos/$updates_repo/git/ref/heads/main" --jq .object.sha) || fail 'Cannot recheck remote main.'
    [ "$head" = "$remote_head" ] || fail 'Remote main changed; draft remains unpublished.'
    remote_tag=$(gh api "repos/$updates_repo/git/ref/tags/$tag" --jq .object.sha) || fail 'Cannot recheck remote tag; draft remains unpublished.'
    [ "$head" = "$remote_tag" ] || fail 'Remote tag changed; draft remains unpublished.'
    if [ -n "$latest_tag" ]; then
        [ "$(gh release view --repo "$updates_repo" --json tagName --jq .tagName)" = "$latest_tag" ] || fail 'Latest release changed; draft remains unpublished.'
    else
        latest_count=$(gh release list --repo "$updates_repo" --exclude-drafts --exclude-pre-releases --limit 1 --json tagName --jq length) || fail 'Cannot recheck releases.'
        [ "$latest_count" -eq 0 ] || fail 'A release appeared; draft remains unpublished.'
    fi
    gh release edit "$tag" --repo "$updates_repo" --draft=false --latest --verify-tag || fail "Publishing failed; inspect release $tag."
}
