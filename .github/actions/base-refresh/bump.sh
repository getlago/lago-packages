#!/usr/bin/env bash
# Writes the new tags of one image (plan.sh JSON lines on stdin) into the
# values files, then opens or updates its PR on base-refresh/<name>. The PR
# body says what changed in the base and why (describe.sh).
# Needs yq, jq, gh (GH_TOKEN with contents + pull-requests write), and crane
# and trivy logged in to the registry.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

body=$(mktemp)
cat >"$body" <<'MD'
Rebuilds the deployed commit on the newest lago-packages base. No source change.
Only `RUNTIME_IMAGE` is set. The build stage uses the Dockerfile's default build image, which can be newer than the deployed build's.

MD

pins=$(cat)
name=$(jq -rs '.[0].name' <<<"$pins")
BRANCH=base-refresh/$name
TITLE="chore($name): rebuild on the fresh lago-packages base"
# Edit on the newest main, not the ref this run checked out: main can move
# the same files during the builds, and the checkout would then refuse.
git fetch -q origin main
git checkout -q -B "$BRANCH" origin/main

applied=
while read -r pin; do
  file=$(jq -r .file <<<"$pin")
  path=$(jq -r .path <<<"$pin")
  old=$(jq -r .old <<<"$pin")
  new=$(jq -r .tag <<<"$pin")
  # Change only `<key>: [<repository>:]<old>`: yq -i would reformat the whole
  # file.
  match="^([[:space:]]*${path##*.}: [\"']?([^[:space:]\"']*:)?)${old//./\\.}([\"']?[[:space:]]*(#.*)?)$"
  # Main moved the tag since the plan: the rebuild is of a commit that is no
  # longer deployed. The next refresh plans the new one.
  current=$(yq "$path" "$file")
  if [[ ${current##*:} != "$old" ]]; then
    echo "::notice::$file: $path is ${current##*:} on main, not $old: skipped" >&2
    continue
  fi
  # Edit the line yq gives for $path: two pins can share a key and a tag
  # (two images built from one commit), so a file-wide match is ambiguous.
  line=$(yq --header-preprocess=false "($path) | select(. != null) | line" "$file")
  if ! [[ $line =~ ^[1-9][0-9]*$ ]] || ! sed -n "${line}p" "$file" | grep -qE "$match"; then
    echo "$file: no single line for $path: $old" >&2
    exit 1
  fi
  sed -E "${line}s|$match|\1$new\3|" "$file" >"$file.tmp" && mv "$file.tmp" "$file"
  value=$(yq "$path" "$file")
  [[ ${value##*:} == "$new" ]] || { echo "$file: $path is not $new" >&2; exit 1; }
  echo "- \`$file\` \`$path\`: \`$old\` → \`$new\`" >>"$body"
  applied+=$pin$'\n'
done <<<"$pins"
pins=$applied

if git diff --quiet; then
  echo "No tag to change." >&2
  exit 0
fi
{
  echo
  describe.sh <<<"$pins"
  echo
  # The run that published each new base: build-base.yaml writes it on the
  # base index. Older bases have no annotation: fall back to the run that sent
  # base-updated (TRIGGER_URL), empty on a scheduled or manual refresh.
  for base in $(jq -r .base <<<"$pins" | sort -u); do
    run=$(crane manifest "$base" 2>/dev/null | jq -r '.annotations["dev.getlago.build-run"] // empty' 2>/dev/null || true)
    run=${run:-${TRIGGER_URL:-}}
    if [[ -n $run ]]; then echo "Base build (\`${base%@*}\`): $run"; fi
  done
  if [[ -n ${RUN_URL:-} ]]; then echo "Refresh run: $RUN_URL"; fi
} >>"$body"
# GitHub refuses a PR body over 65536 characters.
if (( $(wc -c <"$body") > 60000 )); then
  head -c 60000 "$body" >"$body.cut"
  printf '\n\n… cut at 60000 characters.\n' >>"$body.cut"
  mv "$body.cut" "$body"
fi

git commit -qam "$TITLE"
git push --force origin "$BRANCH"

# REST, not `gh pr view/edit`: those also read the PR's requested
# reviewers, and a fine-grained token cannot read team reviewers (CODEOWNERS).
REPO=${GITHUB_REPOSITORY:-$(gh repo view --json nameWithOwner -q .nameWithOwner)}
pr=$(gh api "repos/$REPO/pulls?head=${REPO%%/*}:$BRANCH&state=open" -q '.[0].number // empty')
if [[ -n $pr ]]; then
  gh api -X PATCH "repos/$REPO/pulls/$pr" -F "body=@$body" -q .html_url
else
  gh pr create --base main --head "$BRANCH" --title "$TITLE" --body-file "$body"
fi
