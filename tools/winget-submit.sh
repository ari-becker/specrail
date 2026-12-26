#!/bin/sh
# Proposes the manifests tools/winget-manifests.sh wrote into a directory to
# winget's repository, microsoft/winget-pkgs, as a pull request:
#
#   tools/winget-submit.sh <directory>
#
# gh makes the pull request, as whoever it is logged in as, from a branch of
# their fork of winget-pkgs, which they must have. The Release workflow runs
# this with the token in the secret WINGET_TOKEN, which has to be a classic
# token with the scope public_repo: GitHub lets no other kind open a pull
# request in a repository its owner has no part in. A version that winget has,
# or that an open pull request proposes, is left alone, so this can run again
# after a run that failed. So is any version while the pull request for the
# package's first one is open: a second would propose the same new package,
# further back in the queue. This needs gh and jq.
set -eu

upstream=microsoft/winget-pkgs
package=specrail.specrail

fail() {
  echo "tools/winget-submit.sh: $*" >&2
  exit 1
}

# The first open pull request of winget's repository with each of the quoted
# words $1 in its title, or nothing.
proposed() {
  gh api -X GET search/issues -f q="repo:$upstream is:pr is:open in:title $1" \
    --jq '.items[0].html_url // empty' ||
    fail "could not search the pull requests of $upstream"
}

# Whether winget's repository has the directory $1. A failure to ask is not a
# no.
published() {
  if error=$(gh api --silent "repos/$upstream/contents/$1" 2>&1); then
    return 0
  fi
  case $error in
  *"HTTP 404"*) return 1 ;;
  esac
  fail "could not look for $1 in $upstream: $error"
}

if [ $# -ne 1 ]; then
  echo "usage: tools/winget-submit.sh <directory>" >&2
  exit 2
fi
manifests=$1
for kind in "" .installer .locale.en-US; do
  [ -f "$manifests/$package$kind.yaml" ] ||
    fail "there is no $manifests/$package$kind.yaml: run tools/winget-manifests.sh first"
done
version=$(sed -n 's/^PackageVersion: //p' "$manifests/$package.yaml")
[ -n "$version" ] || fail "$manifests/$package.yaml names no version"

directory=manifests/s/specrail/specrail
if published "$directory/$version"; then
  echo "winget already has $package $version"
  exit 0
fi
open=$(proposed "\"$package\" \"$version\"") || exit 1
if [ -n "$open" ]; then
  echo "$open already proposes $package $version"
  exit 0
fi

# A first version is a new package, whose pull request is where Microsoft asks
# for its license agreement. A later one is from someone who signed it.
if published "$directory"; then
  title="Update: $package to $version"
  signed=x
else
  open=$(proposed "\"$package\"") || exit 1
  if [ -n "$open" ]; then
    echo "$open proposes $package's first version, and is still open:" \
      "$version is not proposed"
    exit 0
  fi
  title="New package: $package version $version"
  signed=" "
fi

login=$(gh api user --jq .login) || fail "could not tell who gh is logged in as"
fork=$login/winget-pkgs
parent=$(gh api "repos/$fork" --jq '.parent.full_name // empty') ||
  fail "$login has no fork of $upstream: run gh repo fork $upstream --clone=false"
[ "$parent" = "$upstream" ] || fail "$fork is not a fork of $upstream"

# The branch starts at the fork's own master, however old that is: the pull
# request holds only what the branch adds to it. Bringing the fork up to date
# would change its workflows, which takes a token with more scopes. A branch
# of this name is from a run that failed, or a pull request that was closed.
branch=$package-$version
base=$(gh api "repos/$fork/git/ref/heads/master" --jq .object.sha) ||
  fail "could not read the master branch of $fork"
gh api --silent -X DELETE "repos/$fork/git/refs/heads/$branch" 2>/dev/null || true
gh api --silent "repos/$fork/git/refs" -f ref="refs/heads/$branch" -f sha="$base" ||
  fail "could not make the branch $branch in $fork"

# The API commits the three files at once, and signs the commit.
# shellcheck disable=SC2016 # $input is GraphQL's.
mutation='mutation($input: CreateCommitOnBranchInput!) {
  createCommitOnBranch(input: $input) { commit { url } }
}'
for kind in "" .installer .locale.en-US; do
  jq -n --arg path "$directory/$version/$package$kind.yaml" \
    --rawfile text "$manifests/$package$kind.yaml" \
    '{path: $path, contents: ($text | @base64)}'
done | jq -s --arg query "$mutation" --arg fork "$fork" --arg branch "$branch" \
  --arg base "$base" --arg title "$title" '{
    query: $query,
    variables: {input: {
      branch: {repositoryNameWithOwner: $fork, branchName: $branch},
      expectedHeadOid: $base,
      message: {headline: $title},
      fileChanges: {additions: .}
    }}
  }' | gh api --silent graphql --input - ||
  fail "could not commit the manifests to $fork"

run=
if [ -n "${GITHUB_RUN_ID:-}" ]; then
  run=", in $GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
fi
body="## 📖 Description

$package $version, from https://github.com/ari-becker/specrail/releases/tag/v$version. specrail's own Release workflow opened this pull request. Before the release, it validated the manifests and installed the package from them on Windows Server 2025 (x64) and Windows 11 (arm64)$run.

## ✅ Checklist

- [$signed] Signed the [Contributor License Agreement](https://cla.opensource.microsoft.com)

## 📦 Manifest Checklist

- [x] Checked that there aren't other open [pull requests](https://github.com/$upstream/pulls) for the same manifest update/change
- [x] This PR only modifies one (1) manifest
- [x] Validated manifest locally with \`winget validate --manifest <path>\`
- [x] Tested manifest locally with \`winget install --manifest <path>\`
- [x] Manifest conforms to the [1.28 schema](https://github.com/$upstream/tree/master/doc/manifest/schema/1.28.0)"
gh api "repos/$upstream/pulls" -f title="$title" -f head="$login:$branch" \
  -f base=master -f body="$body" --jq .html_url ||
  fail "could not open the pull request from $fork"
