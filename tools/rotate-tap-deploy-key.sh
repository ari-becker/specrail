#!/bin/sh
# Gives the Release workflow a new key to push to the Homebrew tap with, and
# takes away the keys it had before:
#
#   tools/rotate-tap-deploy-key.sh
#
# The Release workflow pushes the formula to the tap with the private key in
# the secret HOMEBREW_TAP_DEPLOY_KEY of specrail's repository. This makes a
# new key pair, adds its public key to the tap as a deploy key that may
# write, which is all the key can do, and puts its private key in the
# secret. Only then does it delete the deploy keys it made on earlier runs,
# so that the workflow always has a key that works, and a key that leaked
# stops working. The first run makes the key, and has none to delete.
#
# The private key is never kept: it is written to a directory only you can
# read, which is removed when the script exits. A run that fails part way
# leaves the old keys in place, and the next run deletes any deploy key it
# added. This needs ssh-keygen, and gh logged in as someone who administers
# both repositories.
set -eu

tap=ari-becker/homebrew-specrail
repo=ari-becker/specrail
secret=HOMEBREW_TAP_DEPLOY_KEY
# The title of every deploy key this makes starts with this, and ends with
# the day it was made.
title="specrail Release workflow"

fail() {
  echo "tools/rotate-tap-deploy-key.sh: $*" >&2
  exit 1
}

if [ $# -ne 0 ]; then
  echo "usage: tools/rotate-tap-deploy-key.sh" >&2
  exit 2
fi
command -v ssh-keygen >/dev/null || fail "this needs ssh-keygen"
command -v gh >/dev/null || fail "this needs gh"

# The deploy keys of earlier runs, to delete once the new one is in place.
old=$(gh repo deploy-key list --repo "$tap" --json id,title \
  --jq ".[] | select(.title | startswith(\"$title\")) | .id") ||
  fail "could not list the deploy keys of $tap"

umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM

name="$title $(date -u +%Y-%m-%d)"
ssh-keygen -q -t ed25519 -N '' -C "$name" -f "$work/key"
gh repo deploy-key add "$work/key.pub" --repo "$tap" --title "$name" --allow-write ||
  fail "could not add the deploy key to $tap"
gh secret set "$secret" --repo "$repo" <"$work/key" ||
  fail "could not set the secret $secret of $repo; $tap keeps its old deploy keys"

for id in $old; do
  gh repo deploy-key delete "$id" --repo "$tap" ||
    fail "could not delete the old deploy key $id of $tap"
done
echo "$secret holds the key of the deploy key \"$name\" of $tap"
