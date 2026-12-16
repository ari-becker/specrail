`specrail hook` lets a git server forbid direct pushes to the claim branch in
general while letting claim commits through. specrail decides only whether a
push consists of valid claim commits; the hook script that calls it decides
when to ask. The provider's own branch protection has to let agents push to
the claim branch for the hook to run at all; the hook then becomes the rule.

Some providers also run pre-receive hooks for the pull request merges they
perform themselves, and identify those merges through their own environment
variables. A server hook script therefore typically lets those through and
sends everything else to specrail:

```sh
#!/bin/sh
# Server-side pre-receive hook. How to recognize the provider's own pull
# request merges is provider-specific; is_provider_merge stands in for it.
if is_provider_merge; then exit 0; fi
exec specrail hook pre-receive
```

The same check can run on the client, from a pre-push hook script, so that an
agent learns before pushing that a push to the claim branch would be
rejected. As on the server, the script decides when to ask. People who push
other work to the claim branch should not be stopped, so a script might check
only agents, which name themselves in `SPECRAIL_ASSIGNEE`:

```sh
#!/bin/sh
# Client-side pre-push hook: agents push only claims to the claim branch.
if [ -n "$SPECRAIL_ASSIGNEE" ]; then
  exec specrail hook pre-push "$@"
fi
```

The client hook is a convenience, since `git push --no-verify` skips it; the
server hook is the enforcement. When the project lives in a subdirectory of
the repository, both hooks take `--project <dir>` to say where. Hosted
providers that do not run custom server hooks can get the same effect from a
bot that is allowed to bypass branch protection: agents push claims to a side
branch, and the bot runs the same check and fast-forwards the claim branch.

---

# § 1 Claim commits

## § 1.1 Definition

A claim commit takes, renews or gives up claims, and changes nothing else.
Its claim keys are `assigned` and `assigned-until` and, for any platform,
`assigned_<platform>` and `assigned-until_<platform>`. specrail counts a
commit as a claim commit exactly when the sections below allow it.

### § 1.1.1 Changing claims

specrail MUST count as a claim commit a commit with one parent whose only
changes set, change or remove claim keys in the metadata blocks of spec files
that the parent already has.

### § 1.1.2 One parent

specrail MUST NOT count a commit as a claim commit unless it has exactly one
parent.

### § 1.1.3 Nothing else changed

specrail MUST NOT count a commit as a claim commit when it changes a file
that is not a spec file, adds or deletes a spec file, changes a spec file
outside its metadata blocks other than by adding or removing a whole block,
or changes a key or value of a block that is not a claim key.

### § 1.1.4 Blocks of claim keys

A claim commit MAY add or remove a metadata block that holds only claim keys.

### § 1.1.5 Sections kept

specrail MUST NOT count a commit as a claim commit when a spec file it
changes does not keep the same sections, with the same numbers and titles in
the same order. Removing a block can change them without changing any other
line.

## § 1.2 Valid expiry

Every claim that a claim commit adds or renews MUST have an `assigned-until`
later than the current time and, when `claim_max_hours` is set, no more than
that many hours after the current time.

## § 1.3 No takeovers

A claim commit MUST NOT change the assignee of a section that is held by an
unexpired claim or by an assignment without `assigned-until`, and MUST NOT
claim a section whose ancestor sections or descendants are held that way by a
different assignee.

This protects cooperating agents from each other's accidents, not from a
malicious one. Each commit is checked against its parent alone, and a claim
commit may remove any claim, whoever holds it, since assignee names are not
authenticated and the hook cannot tell who is removing it. So an agent that
sets out to take a held section can: it removes the claim in one commit and
makes its own in the next, in one push if it likes. No specrail command does
that for it. claim refuses a section that another holds
([specs/cli/claim.spec.md § 1.6 Conflicting claims](claim.spec.md#-16-conflicting-claims)),
and release a claim that another holds
([specs/cli/claim.spec.md § 2.2 Only the holder](claim.spec.md#-22-only-the-holder)).
Both commits stay in the history of the claim branch, where they can be seen.
A project that must withstand agents it does not trust has to control who
pushes to the claim branch, which is the git server's to do.

## § 1.4 Claims on platforms

A claim commit MUST NOT take a section's claim on a platform from its holder
either, nor claim a section on a platform while another assignee holds what
[specs/cli/claim.spec.md](claim.spec.md) says keeps that claim off. Every
claim on a platform that a claim commit adds or renews MUST name a platform
that the `specrail.toml` the hook reads declares, that is not a group, and
that is in the section's scope in the commit.

# § 2 Server side

## § 2.1 Input

`specrail hook pre-receive` MUST read the `<old> <new> <ref>` lines that git
passes to a pre-receive hook on stdin, and check only updates to the claim
branch.

## § 2.2 Fast-forward only

It MUST reject an update to the claim branch that is not a fast-forward, that
creates the branch, or that deletes it.

## § 2.3 Only claim commits

It MUST reject an update to the claim branch when any commit in
`<old>..<new>` is not a claim commit, or breaks the rules for claim commits on
expiry or takeovers.

## § 2.4 Without a working tree

It MUST run in a bare repository without a project root, reading
`specrail.toml` and spec files from git objects, and MUST decide whether a ref
is the claim branch using the `specrail.toml` at the root of the ref's old
tip, or of its new tip when the update creates the ref.

## § 2.5 Rejection messages

For each rejected update, it MUST print to stderr one line naming the first
offending commit and the change that disqualifies it. It MUST exit with
status 1 when it rejects any update, and 0 otherwise.

## § 2.6 Project directory

Given `--project <dir>`, pre-receive MUST read `specrail.toml` from `<dir>` in
each tip instead of from the root of its tree, and MUST take the spec root as
relative to `<dir>`. It MUST exit with status 2 when `<dir>` is absolute or
contains a `..` component.

# § 3 Client side

## § 3.1 Input

`specrail hook pre-push` MUST read the
`<local-ref> <local-sha> <remote-ref> <remote-sha>` lines that git passes to a
pre-push hook on stdin, and apply the server-side checks to updates of the
claim branch when pushing to the claim remote.

## § 3.2 Unknown remote tip

When the remote's tip of the claim branch is not present locally, it MUST
reject the push and suggest fetching first.

## § 3.3 Project directory

Given `--project <dir>`, pre-push MUST use the project whose `specrail.toml`
is in `<dir>` under the top of the working tree, instead of searching from the
working directory, and MUST exit with status 2 when `<dir>` holds no
`specrail.toml`.

## § 3.4 The remote's configuration

pre-push MUST judge a push by the `specrail.toml` of the remote's tip of the
claim branch, as the server does, using the working tree's only to tell the
claim remote and branch, and MUST NOT check a push whose remote tip holds no
`specrail.toml`. The working tree's may be older or newer than the remote's,
and judged by it, a valid claim could be refused or an invalid one let
through.
