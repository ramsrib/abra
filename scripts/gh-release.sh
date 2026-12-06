#!/usr/bin/env bash
# `make release`: release from GitHub Actions and follow the run.
#
#   gh-release.sh [patch|minor|major] [--verify]
#
# The workflow bumps the version (patch by default), commits and pushes the
# bump to main, builds, signs, notarizes, publishes the GitHub release and
# bumps the cask. It releases origin/main, so this refuses while this checkout
# has commits that are not pushed. --verify signs and notarizes the current
# version without bumping or publishing anything.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO=ramsrib/abra

bump=patch verify=false
for arg in "$@"; do
    case $arg in
        patch|minor|major) bump=$arg ;;
        --verify) verify=true ;;
        *) echo "usage: gh-release.sh [patch|minor|major] [--verify]" >&2; exit 2 ;;
    esac
done

# On a Mac signed in to several GitHub accounts, act as the repo's owner.
export GH_TOKEN=${GH_TOKEN:-$(gh auth token --user ramsrib 2>/dev/null || gh auth token)}

git fetch -q origin main
if [[ -n $(git rev-list origin/main..HEAD) ]]; then
    echo "!! unpushed commits on $(git branch --show-current): the release builds origin/main, push first" >&2
    exit 1
fi

since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
gh workflow run release -R "$REPO" --ref main -f bump="$bump" -f verify="$verify"

run=""
for _ in $(seq 30); do
    run=$(gh run list -R "$REPO" -w release -e workflow_dispatch -L 5 \
        --json databaseId,createdAt --jq "[.[] | select(.createdAt >= \"$since\")][-1].databaseId // empty")
    [[ -n $run ]] && break
    sleep 2
done
[[ -n $run ]] || { echo "!! the run did not show up; see gh run list -R $REPO -w release" >&2; exit 1; }

echo "== https://github.com/$REPO/actions/runs/$run"
status=0
gh run watch "$run" -R "$REPO" --exit-status --interval 15 >/dev/null || status=$?
gh run view "$run" -R "$REPO" --log 2>/dev/null | sed -nE 's/.*Z (== .*|   asset: .*|   .*sha256.*|!! .*)$/\1/p' || true
if [[ $status -ne 0 ]]; then
    echo "!! release run failed: gh run view $run -R $REPO --log-failed" >&2
    exit $status
fi

# Bring the version bump home.
if [[ $verify == false && -z $(git status --porcelain) && $(git branch --show-current) == main ]]; then
    git pull -q --ff-only origin main && echo "== pulled the bump: $(git log --oneline -1)"
fi
