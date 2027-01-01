#!/usr/bin/env bash
# Sync this fork with upstream OpenListTeam/OpenList-Frontend.
#
# Policy:
#   0. Release gate (weekly Saturday check): only sync when upstream has
#      a new formal release (latest stable vX.Y.Z tag reachable from
#      upstream/main) that this fork has not released yet. If the latest
#      upstream formal release already exists here, exit without changing
#      anything — upstream commits without a formal release do not
#      trigger a sync. FORCE_SYNC=true (manual workflow_dispatch input)
#      bypasses the gate.
#   1. Before syncing, first push a backup branch
#      backup/pre-sync-<UTC timestamp> pointing at the current main.
#      Nothing is modified before the backup exists on the remote.
#   2. Try a normal merge of upstream/main. A clean merge preserves all
#      local changes.
#   3. If the merge conflicts, abort it, reset main to upstream/main, and
#      cherry-pick the local commits one by one. Commits that still
#      conflict are skipped (they remain fully preserved on the backup
#      branch) and reported in the run summary and a GitHub issue.
#   4. If any local commit was skipped, restore the preserved files from
#      the backup branch: the sync machinery, the fork build_release.yml,
#      LOCAL_CHANGES.md, and src/pages/home/toolbar/Share.tsx (a deliberate
#      full-file fork override; see .github/LOCAL_CHANGES.md).
#   5. Keep the .github/workflows directory exactly as it was before the
#      sync: pushes made with the Actions GITHUB_TOKEN are rejected when
#      they create or update workflow files. Upstream changes to workflow
#      files are therefore not applied automatically; they are listed in
#      the run summary and a GitHub issue for manual review. (Upstream-only
#      workflows that cannot work in this fork — Gitee mirror, Crowdin/
#      i18n bot, auto-format bot — were deleted once at setup time and
#      stay deleted because the directory is preserved as-is.)
#   6. Push main (restarting the sync if main moved meanwhile), mirror
#      upstream tags except the release tag being built, then trigger
#      build_release.yml for the latest upstream version if this
#      repository has no release for it.
set -euo pipefail

UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/OpenListTeam/OpenList-Frontend.git}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-main}"
MAIN_BRANCH="${MAIN_BRANCH:-main}"
GH="${GH_BIN:-gh}"
ATTEMPT="${SYNC_ATTEMPT:-1}"

# Pin gh to THIS repository. Without GH_REPO, gh resolves the base repo
# from the git remotes and picks the upstream remote in a fork checkout,
# which made release checks, workflow dispatch and issue creation target
# OpenListTeam/OpenList-Frontend instead of this fork (first sync run,
# 2026-12-10: release v4.2.10 was wrongly reported as already existing).
if [ -n "${GITHUB_REPOSITORY:-}" ]; then
  export GH_REPO="$GITHUB_REPOSITORY"
fi

PRESERVED_FILES=(
  ".github/workflows/sync_upstream.yml"
  ".github/scripts/sync_upstream.sh"
  ".github/workflows/build_release.yml"
  ".github/LOCAL_CHANGES.md"
  "src/pages/home/toolbar/Share.tsx"
)
WF_CHANGES=""

summary() {
  echo "$1"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    echo "$1" >> "$GITHUB_STEP_SUMMARY"
  fi
}

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

if ! git remote get-url upstream >/dev/null 2>&1; then
  git remote add upstream "$UPSTREAM_URL"
fi
git fetch upstream "$UPSTREAM_BRANCH"
git fetch upstream '+refs/tags/*:refs/upstream-tags/*'
git fetch origin "$MAIN_BRANCH"

git checkout -B "$MAIN_BRANCH" "origin/$MAIN_BRANCH"
MAIN_HEAD="$(git rev-parse HEAD)"
UP_HEAD="$(git rev-parse "upstream/$UPSTREAM_BRANCH")"
summary "## Upstream sync (attempt $ATTEMPT)"
summary "- Local main before sync: \`$MAIN_HEAD\`"
summary "- Upstream $UPSTREAM_BRANCH: \`$UP_HEAD\`"

# Latest stable upstream release tag reachable from upstream/main.
LATEST_TAG="$(git for-each-ref --merged="upstream/$UPSTREAM_BRANCH" --sort=-v:refname --format='%(refname:strip=2)' refs/upstream-tags/ | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)"
summary "- Latest upstream formal release tag: \`${LATEST_TAG:-none}\`"

# release_exists <tag>: 0 = release exists here, 1 = not found, 2 = error.
release_exists() {
  local out
  if out="$("$GH" release view "$1" 2>&1 >/dev/null)"; then
    return 0
  fi
  case "$out" in
    *"not found"*|*"Not Found"*) return 1 ;;
    *) echo "$out" >&2; return 2 ;;
  esac
}

if [ "${FORCE_SYNC:-false}" != "true" ]; then
  if [ -z "$LATEST_TAG" ]; then
    summary "- No upstream formal release tag found; nothing to do."
    exit 0
  fi
  set +e
  release_exists "$LATEST_TAG"
  gate_rc=$?
  set -e
  if [ "$gate_rc" -eq 0 ]; then
    summary "- No new formal upstream release (latest \`$LATEST_TAG\` already released here); leaving everything unchanged."
    exit 0
  elif [ "$gate_rc" -eq 2 ]; then
    summary "- Could not check whether release \`$LATEST_TAG\` exists here; aborting without changes."
    exit 1
  fi
  summary "- New formal upstream release \`$LATEST_TAG\` not yet released here; syncing."
else
  summary "- FORCE_SYNC=true; bypassing the formal-release gate."
fi

MODE="noop"
BACKUP_BRANCH=""
SKIPPED=()
APPLIED=()

if git merge-base --is-ancestor "upstream/$UPSTREAM_BRANCH" HEAD; then
  summary "- Upstream is already contained in local main; no merge needed."
else
  BACKUP_BRANCH="backup/pre-sync-$(date -u +%Y%m%d-%H%M%S)"
  if [ "$ATTEMPT" -gt 1 ]; then
    BACKUP_BRANCH="$BACKUP_BRANCH-r$ATTEMPT"
  fi
  git branch "$BACKUP_BRANCH" HEAD
  git push origin "$BACKUP_BRANCH"
  summary "- Backup branch pushed before any change: \`$BACKUP_BRANCH\`"

  MERGE_BASE="$(git merge-base HEAD "upstream/$UPSTREAM_BRANCH")"
  WF_CHANGES="$(git diff --name-only "$MERGE_BASE" "upstream/$UPSTREAM_BRANCH" -- .github/workflows || true)"
  mapfile -t OWN_COMMITS < <(git rev-list --reverse --no-merges "$MERGE_BASE..HEAD")
  summary "- Local commits since merge base: ${#OWN_COMMITS[@]}"

  if git merge --no-edit "upstream/$UPSTREAM_BRANCH"; then
    MODE="merge"
    summary "- Merge of upstream succeeded cleanly; all local changes preserved."
  else
    git merge --abort
    MODE="cherrypick"
    summary "- Merge conflicted; falling back to reset + cherry-pick."
    git reset --hard "upstream/$UPSTREAM_BRANCH"
    for c in "${OWN_COMMITS[@]}"; do
      subject="$(git log -1 --format=%s "$c")"
      if git cherry-pick "$c" >/dev/null 2>&1; then
        APPLIED+=("$c $subject")
      else
        git cherry-pick --abort || true
        SKIPPED+=("$c $subject")
        summary "- Skipped conflicting local commit: \`$c\` $subject"
      fi
    done
    summary "- Cherry-picked ${#APPLIED[@]} local commit(s), skipped ${#SKIPPED[@]}."

    if [ "${#SKIPPED[@]}" -gt 0 ]; then
      for f in "${PRESERVED_FILES[@]}"; do
        if git cat-file -e "$BACKUP_BRANCH:$f" 2>/dev/null; then
          git checkout "$BACKUP_BRANCH" -- "$f"
        fi
      done
      git add -A -- .github src/pages/home/toolbar/Share.tsx
      if ! git diff --cached --quiet; then
        git commit -m "chore(sync): restore preserved fork files after conflicted sync"
        summary "- Restored preserved fork files from backup branch (review upstream changes to build_release.yml / Share.tsx if they were overridden)."
      fi
    fi
  fi

  # Preserve the workflows directory exactly as before the sync (see
  # policy point 5): drop workflow files that only exist upstream and
  # restore the pre-sync contents of the rest.
  for f in .github/workflows/*; do
    [ -e "$f" ] || continue
    if ! git cat-file -e "$BACKUP_BRANCH:$f" 2>/dev/null; then
      git rm -q "$f"
    fi
  done
  git checkout "$BACKUP_BRANCH" -- .github/workflows
  git add -A -- .github/workflows
  if ! git diff --cached --quiet; then
    git commit -m "chore(sync): keep fork workflow files (upstream workflow changes need manual review)"
    summary "- Kept pre-sync workflow files; upstream workflow changes were not applied automatically."
  fi
  if [ -n "$WF_CHANGES" ]; then
    summary "- Upstream changed workflow files since merge base:"
    while IFS= read -r wf; do
      summary "  - \`$wf\`"
    done <<< "$WF_CHANGES"
  fi

  # If main moved on the remote while we worked (e.g. another bot pushed),
  # restart the whole sync from the new head instead of overwriting it.
  git fetch origin "$MAIN_BRANCH"
  if [ "$(git rev-parse "origin/$MAIN_BRANCH")" != "$MAIN_HEAD" ]; then
    if [ "$ATTEMPT" -lt 3 ]; then
      summary "- Remote main moved during sync; restarting (attempt $((ATTEMPT + 1)))."
      SYNC_ATTEMPT=$((ATTEMPT + 1)) exec bash "$0"
    fi
    summary "- Remote main kept moving; giving up after $ATTEMPT attempts."
    exit 1
  fi

  git push --force-with-lease="$MAIN_BRANCH:$MAIN_HEAD" origin "$MAIN_BRANCH"
  summary "- Pushed synced main: \`$(git rev-parse HEAD)\` (mode: $MODE)"
fi

# Mirror upstream tags, except tags that already have a release here and
# except LATEST_TAG: the release build creates that tag at the built
# commit, so it must not pre-exist pointing at the upstream commit.
while IFS= read -r tag; do
  [ -n "$tag" ] || continue
  case "$tag" in
    v0.0.0) continue ;;  # upstream placeholder tag; not a release
    v[0-9]*) ;;
    *) continue ;;  # skip non-version tags such as edge / beta-media
  esac
  if [ "$tag" = "$LATEST_TAG" ]; then
    continue
  fi
  if "$GH" release view "$tag" >/dev/null 2>&1; then
    continue
  fi
  if [ -n "$(git tag -l "$tag")" ]; then
    continue  # already present here (mirrored earlier or a fork tag)
  fi
  git push origin "+refs/upstream-tags/$tag:refs/tags/$tag" >/dev/null 2>&1 || \
    summary "- Warning: could not mirror tag \`$tag\`"
done < <(git for-each-ref --format='%(refname:strip=2)' refs/upstream-tags/)

if [ -z "$LATEST_TAG" ]; then
  summary "- No upstream release tag found; skipping release."
elif "$GH" release view "$LATEST_TAG" >/dev/null 2>&1; then
  summary "- Release \`$LATEST_TAG\` already exists here; skipping release build."
else
  VERSION="${LATEST_TAG#v}"
  "$GH" workflow run build_release.yml --ref "$MAIN_BRANCH" -f version="$VERSION"
  summary "- Triggered build_release.yml for version \`$VERSION\` (upstream tag \`$LATEST_TAG\`)."
fi

if [ "${#SKIPPED[@]}" -gt 0 ] || [ -n "$WF_CHANGES" ]; then
  BODY="The weekly upstream sync on $(date -u +%Y-%m-%d) needs manual review.

Backup branch (contains the exact pre-sync main): \`$BACKUP_BRANCH\`
"
  if [ "${#SKIPPED[@]}" -gt 0 ]; then
    BODY="$BODY
## Skipped local commits

These local commits conflict with upstream and were not re-applied:

"
    for s in "${SKIPPED[@]}"; do
      BODY="$BODY- \`$s\`
"
    done
    BODY="$BODY
Preserved fork files (sync machinery, build_release.yml, Share.tsx override) were restored from the backup branch automatically. For any other skipped commit, restore it manually with \`git cherry-pick <sha>\` from the backup branch and resolve the conflict, or copy the needed files from \`$BACKUP_BRANCH\`. If build_release.yml or Share.tsx was restored over upstream changes, review the upstream diff for those files.
"
  fi
  if [ -n "$WF_CHANGES" ]; then
    BODY="$BODY
## Upstream workflow changes not applied

Pushes made with the Actions GITHUB_TOKEN cannot create or update workflow files, so the sync kept the pre-sync .github/workflows directory. Upstream changed these workflow files since the merge base; review and apply the relevant parts manually:

"
    while IFS= read -r wf; do
      BODY="$BODY- \`$wf\`
"
    done <<< "$WF_CHANGES"
  fi
  "$GH" issue create \
    --title "Upstream sync needs review: $(date -u +%Y-%m-%d) (${#SKIPPED[@]} skipped commit(s), workflow changes: $([ -n "$WF_CHANGES" ] && echo yes || echo no))" \
    --body "$BODY" || summary "- Warning: could not create review issue."
fi

summary "- Sync finished."
