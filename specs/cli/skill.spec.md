Agents learn the specrail workflow from a skill: a Markdown file of
instructions that an agent loads when it works with specs. The skill is
compiled into the binary so it always matches the installed version.
`specrail skill` prints it so it can be installed wherever a given agent looks
for skills, for example `.claude/skills/specrail/SKILL.md`.

Claims are optional. They exist for durable agents and autonomous software
factories, where many agents pick work from the same specs at once. An agent
that a person drives from a terminal does not claim: the person already knows
what it is working on. The `SPECRAIL_ASSIGNEE` environment variable marks the
difference. Whoever runs agents as a fleet sets it to each agent's name, and
`specrail claim` already uses it as the claimant.

---

# § 1 The skill

## § 1.1 Output

`specrail skill` MUST print the embedded skill to stdout as Markdown that
starts with the YAML front matter agent skills use, containing `name` and
`description`.

## § 1.2 Workflow

The skill MUST instruct the agent to run `specrail context` before working on
a section, to add a reference line with `verifies` to each test that verifies
a leaf, to write a citation with `see` wherever else in code or documentation
it names a section, to
run `specrail check` until it passes, to use `specrail fmt`, `specrail mv`
and `specrail swap` instead of editing section numbers, titles, references or
the order of sections by hand, and to use `specrail rm` instead of deleting
sections by hand.

## § 1.3 When to claim

The skill MUST tell the agent to claim sections only when the
`SPECRAIL_ASSIGNEE` environment variable is set or its user or operator asks
it to, and otherwise not to claim at all.

## § 1.4 How to claim

For an agent that claims, the skill MUST instruct it to claim a section with
`specrail claim` before working on it, to start its work branch from the claim
commit, to renew the claim before it expires, and to remove the claim in the
change that finishes the work, or with `specrail release` when giving up.

## § 1.5 Claims held by others

When a section the agent is about to work on has an unexpired claim by someone
else, the skill MUST tell an agent that claims to choose other work, and an
agent that does not claim to point the claim out to its user before starting.

## § 1.6 Writing specs

The skill MUST explain the spec format: parent files, the separator between
context and sections, section headings, requirements only in leaves,
uppercase requirement keywords, and metadata blocks.

## § 1.7 Tests that verify several sections

The skill MUST tell the agent to put a test's reference lines together,
directly above it; to look at which other sections a section's tests also
verify before splitting, moving or removing it; and to answer a warning
that a test verifies too many sections by splitting the test, never by
separating or removing its reference lines.

## § 1.8 Safe to install

The skill MUST NOT contain a line that specrail reads as a reference or a
citation, so that installing it inside a project does not make
`specrail check` fail there.

## § 1.9 Platforms

The skill MUST explain platforms: that a section with a scope needs a test
from each platform in it, which the test's file decides; the per-platform
keys, and how to plan a platform still behind and finish it; and that an
agent that claims claims one platform with `--platform`.

## § 1.10 Stale references

A section removed by hand leaves its number to the section after it, and
check then shows that one for the removed section's references, since from
the specs alone a removal looks like a retitle. The skill MUST tell the
agent to read a section that a stale reference's diagnostic shows, and to
make the reference name it only when the test proves it, and otherwise to
remove the reference, with the test when it verifies nothing else.

## § 1.11 The judge

The skill MUST tell the agent, for a project that uses the judge, to run
`specrail judge` when check reports a subject with no verdict, once its
tests and specs are done, and to commit `specrail.verdicts` with them. It
MUST tell the agent that a requirement in doubt calls for a test that
plainly checks it, in the test's own lines and in a test of its own when it
was checked in passing among other requirements, or for clearer wording of
the requirement. It MUST tell the agent that a kept verdict, which check warns of,
is a doubt of the current model all the same, to settle as one when it works
on the leaf. It MUST tell the agent to leave accepting a verdict and
exempting a section to the people who review its work.
