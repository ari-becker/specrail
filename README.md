# specrail
Spec-driven-development, on guardrails, for coding agents and humans alike

specrail keeps natural-language specs linked to the tests that prove them.
Requirements live in numbered sections of Markdown files. A test names the
requirement it verifies in a one-line comment. `specrail check` fails while
any finished requirement has no test, or while any comment no longer matches
the section it names. That gives an agent a signal to work against: a check
that passes only once the spec is covered.

specrail is built for AI agents first. Everything it reads and prints is easy
to find with `rg` and costs few tokens. It never runs tests; it tracks that
every requirement is claimed by at least one, and for a product on several
platforms, by one from each platform it holds on. A project can also have a
model judge whether those tests still check what their requirements say.

## A spec and its test

specrail is specified with specrail. This is the start of
[`specs/cli/init.spec.md`](specs/cli/init.spec.md):

````markdown
`specrail init` sets up a project. Unlike most commands, it does not need an
existing `specrail.toml`.

---

# § 1 Initializing a project

## § 1.1 Create config

`specrail init` MUST create `specrail.toml` in the working directory with
`spec_root = "specs"`, and MUST create the `specs` directory when it does not
exist.

## § 1.2 Root file

`specrail init` MUST create `root.spec.md` in the spec root when it does not
exist. The file MUST hold only context explaining its purpose, so that
`specrail check` passes on the new project. git does not track empty
directories, and without this file a fresh clone would have no spec root at
all.
````

And this is the test in [`src/init.zig`](src/init.zig) that verifies both
sections:

```zig
// specrail: verifies specs/cli/init.spec.md § 1.1 Create config
// specrail: verifies specs/cli/init.spec.md § 1.2 Root file
test "init sets up a project that check accepts" {
    ...
}
```

The comment lines are the whole link. If either section is renumbered or
retitled, `specrail check` reports the reference as stale, and `specrail mv`
or `specrail fmt` rewrites it, here in this README as well as in the test.
A line that only mentions a section, in production code, in documentation or
in another spec's prose, says `see` where a test's says `verifies`. That is a
citation: `check` and the commands treat it like a reference, but it proves
nothing, so it never counts toward coverage. The word makes each kind easy to
find: `rg 'specrail: verifies specs/cli/'` finds the tests of a directory of
specs, `rg 'specrail: see '` finds the citations, and
`rg 'init.spec.md § 1.1'` finds every line that names a section. A
section that is not built yet carries `status = "planned"` in a metadata
block, and `check` counts it apart instead of asking for its test. One that
is built but has no test yet, as in a backfill of an existing product,
carries `status = "unverified"`: `check` counts it apart too, and once a test
references it, fails until the status is removed.

Specs form one tree. `specs/cli.spec.md` is the parent of `specs/cli/`, and
its context applies to every spec below it. `specs/root.spec.md` is the root
of the tree. `specrail context` prints what an agent should read before
working on a section: the context of every spec above it, its ancestors, the
section itself, its dependencies and the tests that already verify it.

[`specs/`](specs) is the full specification of specrail, and
[`specs/root.spec.md`](specs/root.spec.md) is the place to start.

## Installing

specrail is a single binary, and it needs `git` at run time.

On Debian 13, or a system based on it, [`install.sh`](install.sh) installs
the Debian package from a
[release](https://github.com/ari-becker/specrail/releases), for amd64 or
arm64, and git with it. In the Dockerfile of an image for CI:

```dockerfile
FROM debian:trixie-slim
ARG SPECRAIL_VERSION=0.5.0
ADD https://raw.githubusercontent.com/ari-becker/specrail/v${SPECRAIL_VERSION}/install.sh /tmp/install-specrail.sh
RUN sh /tmp/install-specrail.sh "$SPECRAIL_VERSION" \
 && rm -rf /tmp/install-specrail.sh /var/lib/apt/lists/*
```

The script runs as root, and runs `apt-get update`, hence the `rm`. It
installs curl first when the image has none, and the latest release when it
is given no version. `specrail --version` prints the version installed.

On a Mac with Apple silicon, or on Linux on amd64 or arm64, install it with
[Homebrew](https://brew.sh):

```sh
brew install ari-becker/specrail/specrail
```

That taps
[`ari-becker/homebrew-specrail`](https://github.com/ari-becker/homebrew-specrail)
and trusts its specrail formula, and nothing else in the tap. The formula
installs the binary of the latest release, and `brew upgrade` installs the
next. The Linux binary is static, so it runs on any distribution.

On a Mac without Homebrew, download the binary from the latest release,
check it against its checksum, and put it on your `PATH`:

```sh
latest=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/ari-becker/specrail/releases/latest)
version=${latest##*/tag/v}
name=specrail-$version-macos-arm64
curl -fsSLO "https://github.com/ari-becker/specrail/releases/download/v$version/$name.tar.gz"
curl -fsSLO "https://github.com/ari-becker/specrail/releases/download/v$version/$name.tar.gz.sha256"
shasum -a 256 -c "$name.tar.gz.sha256"
tar -xzf "$name.tar.gz"
mkdir -p ~/.local/bin && install -m 0755 "$name/specrail" ~/.local/bin/
```

The binary is not signed or notarized. macOS runs it when Homebrew or `curl`
fetched it, as above, because neither marks what it downloads as
quarantined. A browser does, and macOS then refuses to open the binary until
`xattr -d com.apple.quarantine specrail` removes the mark.

Elsewhere, build it with Zig 0.17.1:

```sh
git clone https://github.com/ari-becker/specrail.git
cd specrail
zig build -Doptimize=ReleaseSafe --prefix ~/.local
```

That installs `~/.local/bin/specrail`.

## Getting started

In the root of a git repository:

```sh
specrail init        # creates specrail.toml and specs/root.spec.md
specrail check       # passes: there is nothing to cover yet
```

Then write specs under `specs/` and reference them from tests.

## Commands

| Command | Purpose |
| --- | --- |
| `specrail init` | Create `specrail.toml` and the spec root |
| `specrail check` | Verify specs, references and coverage |
| `specrail judge` | Ask a model whether tests still check what their requirements say |
| `specrail context` | Print what to read before working on a section |
| `specrail fmt` | Renumber sections, rewrite references, normalize spec files |
| `specrail mv` | Move or retitle a section, spec file or directory, rewriting references |
| `specrail swap` | Exchange two sections, rewriting references |
| `specrail rm` | Remove a section, spec file or directory once nothing names it |
| `specrail diff` | Show how the specs changed since a revision, section by section |
| `specrail claim` | Take a section for a limited time |
| `specrail release` | Give up a claim early |
| `specrail hook` | Check pushes to the claim branch, from git hook scripts |
| `specrail lsp` | Run the language server |
| `specrail skill` | Print the agent skill |

Sections are named on the command line the way a test names them, so a
reference or a citation can be pasted straight into a command, word and all.
`%` can stand in for `§`:

```sh
specrail context 'specs/cli/init.spec.md % 1.1'
specrail mv 'specs/cli/init.spec.md § 1.1 Create config' \
            'specs/cli/init.spec.md § 1.1 Create the config file'
```

`fmt`, `mv` and `swap` rewrite every reference, citation and dependency that
names what they change, so section numbers and titles are never edited by
hand. `rm` removes a section, a spec file or a directory of specs only once
nothing outside it names what it removes: it lists what does, and the tests
go first. A section deleted by hand leaves its references behind, and once
the sections after it are renumbered, they look as if they named the next.
`specrail <command> --help` describes each command, and `specs/cli/`
specifies it.

## Agents

Agents learn the workflow from a skill that is compiled into the binary, so
it always matches the installed version. Install it wherever your agent looks
for skills; for Claude Code:

```sh
mkdir -p .claude/skills/specrail
specrail skill > .claude/skills/specrail/SKILL.md
```

## Platforms

A product that ships on several platforms, such as the Android, iOS and
Windows clients of one app, can require a test from each of them, since a
test on one proves nothing about the others. `specrail.toml` declares the
platforms, the test files of each, and groups of them:

```toml
[[platforms]]
name    = "android"
include = ["clients/android/**", "clients/shared/**"]

[[platforms]]
name    = "ios"
include = ["clients/ios/**", "clients/shared/**"]

[[platforms]]
name    = "windows"
include = ["clients/windows/**"]

[[platforms]]
name    = "clients"
members = ["android", "ios", "windows"]
```

A section names the platforms its requirements must be verified on, and the
sections below it inherit them:

```toml
platforms        = ["clients"]
excluded_android = "Android has no menu bar"
status_windows   = "planned"
```

Each platform in a section's scope gives it a cell, with a status and a
coverage of its own. `check` asks for a test from each platform whose cell is
done, and a test in a file that two platforms share covers both. A section
with no `platforms` above it works as before, so a project that declares no
platforms sees no change. `rg 'status_windows'` finds every section still owed
on Windows. `mv` and `swap` keep a section's cells wherever it moves, and
`specrail claim --platform` lets agents build one section on several
platforms at once.
[`specs/format/platforms.spec.md`](specs/format/platforms.spec.md) specifies
them.

## The judge

A test can claim a requirement and check something else: the requirement was
reworded after the test was written, or a test added between a test and its
reference lines took them over. `specrail check` counts both as covered. A
project can opt in to a judge, a decision model that is asked, for each
requirement, whether the tests that claim it still check what it says:

```toml
judge_provider = "gemini"             # or "typesafe"
judge_model    = "gemini-decision-1"  # or "jev-1.14.0"
```

`specrail judge` asks about each leaf whose prose, context or tests changed
since it was last judged, and records the answers in `specrail.verdicts`,
which is committed with the specs. It reads the API key from the provider's
own variable, `GEMINI_API_KEY` or `TYPESAFE_API_KEY`. `specrail check` then
holds the project to the verdicts, offline: a leaf without a verdict, or a
requirement the judge is less than 80% sure of, fails the check. A doubt is a
prompt to make a test check its requirement plainly, or to word the
requirement more clearly. A reviewer can accept a verdict with
`specrail judge --accept`, or take a section out of judging with
`unjudged = "the reason"`.

Each request sends a leaf, the specs above it and its tests' code to the
provider. A free tier may use what it is sent, so read the provider's terms
before judging code that is not public.

On Gemini's free tier, judging all of specrail's own subjects, some 350 of
them, takes about half an hour, nearly all of it spent waiting within the
tier's limit of 50,000 input tokens a minute. Gemini's first paid tier allows
sixty times that, enough for all of them in under a minute, and Typesafe
answered more than 200 requests a second when it was measured.
`judge_concurrency` or `--jobs` sets how many requests are in flight at once.
A project with many specs can also bring the judge in a part at a time, and
widen it as the verdicts settle:

```toml
judge_include = ["specs/billing/**"]
```

[The case study](website/case-studies/self-judge/README.md) tells what the
judge found in specrail's own tests, and
[`specs/cli/judge.spec.md`](specs/cli/judge.spec.md) specifies it.

## Claims, for fleets of agents

When many agents pick work from the same specs at once, `specrail claim`
lets one of them take a section for a limited time. It pushes a tiny commit
to `main` that records who holds the section and until when. git accepts only
one of two racing pushes, so two agents never build the same thing. An agent
that a person drives from a terminal does not need claims.

```sh
export SPECRAIL_ASSIGNEE=agent-7
specrail claim 'specs/cli/init.spec.md § 1.3 Spec root option' --for 2h
```

`specrail hook` lets a git server accept direct pushes to `main` only when
they are valid claim commits. [`specs/cli/hook.spec.md`](specs/cli/hook.spec.md)
has example server and client hook scripts.

## Editors

`specrail lsp` is a language server: go to definition from a reference or a
citation to its section, find everything that names a section, hover,
completion of words, paths and headings, diagnostics as you type, rename,
formatting, a renumbering action, and reference updates when spec files are
moved. It finds the project from the editor's workspace folder.

Neovim 0.11 or later:

```lua
vim.lsp.config('specrail', {
  cmd = { 'specrail', 'lsp' },
  root_markers = { 'specrail.toml' },
})
vim.lsp.enable('specrail')
```

Emacs, with eglot, listing the modes of your specs and tests:

```elisp
(with-eval-after-load 'eglot
  (add-to-list 'eglot-server-programs
               '((markdown-mode python-mode zig-mode) . ("specrail" "lsp"))))
```

Neither Neovim's built-in client nor eglot tells servers when files are
moved, so moving a spec file there leaves its references behind, and
`specrail check` reports them as dangling. `specrail mv` moves the file and
rewrites them.

## Developing specrail

```sh
zig build test        # unit and integration tests, then specrail check on this repository
zig build lint        # zlinter, with the rules in tools/lint/
zig build test-lsp    # the language server driven by pytest-lsp; needs uv
tools/fuzz-for.sh 60  # search for inputs that break a fuzz test for an hour, on every core

tools/fuzz-for.sh 60 "fuzz: any text is a document"  # only the fuzz tests so named
zig build test -Doptimize=ReleaseSafe --fuzz=100K  # 100K runs of each fuzz test, on one core
```

`zig build test-lsp` plays the clients of VS Code, Neovim and Emacs against
the server, using their recorded capabilities, and compares every edit the
server returns with what the CLI does.

`zig build test` needs `git`, and on macOS and Linux `openssl`: one test
serves a self-signed certificate with `openssl s_server`, to check that
`specrail judge` refuses a server the operating system does not trust. On
Windows, the same test uses PowerShell and .NET, which Windows has.

The fuzz tests check properties against made-up inputs: fmt changes nothing
in its own output and keeps references and citations matching; mv and swap
keep every one that matched, lose no prose or title, and put each section
where they say, and a swap undoes itself; the hook accepts every claim and release
that `specrail claim` and `specrail release` write; the language server
answers every request about any project exactly once, its rename and
formatting do what mv and fmt do, and every heading it completes names its
section exactly; diff shows nothing between a project and itself, and only
renumbering and rewritten citations between a project and what fmt makes of
it; and the parsers take any text. `zig build test` runs each of them on
fixed seeds; `--fuzz` searches further. Without the `=100K`, it
runs a fuzzer on every core, which pass each other what they find, and a web
UI, and it never stops; `tools/fuzz-for.sh` runs it until a deadline. Every
fuzz test keeps the inputs it found in `.zig-cache/f`, and starts from them
the next time. Fuzzing needs a ReleaseSafe build: Debug builds for x86_64 use
Zig's own backend, which does not instrument code for the fuzzer. A failing
input is saved in `.zig-cache/f/crash`, and
`zig build test -Dfuzz-input=.zig-cache/f/crash` replays it. `zig build test
--fuzz` does not stop when a fuzz test fails, and with `=100K` it exits 0;
`tools/fuzz-for.sh` watches for that file instead. `-Dtest-filter=<name>`
builds only the tests so named.

On every push, CI runs the tests on Linux and macOS, lint, and the language
server tests. The Fuzz workflow gives every fuzz test a job of its own, on
all of its runner's cores, all of them at once: for 5 hours 50 minutes every
night, just inside the 6 hours GitHub allows a job, and for a quarter of an
hour on every pull request. Each job starts from the inputs its fuzz test
found the night before, with a seed no other job has had, and keeps any
input that fails as an artifact to replay.

To release, set `.version` in `build.zig.zon` and push the tag `v<version>`
of that commit. The Release workflow runs the tests on amd64 and arm64,
builds a Debian package for each with `tools/package-deb.sh`, installs it
with `install.sh` on Debian 13, and builds and tries a binary for each of
Linux amd64, Linux arm64 and macOS on Apple silicon with
`tools/package-tarball.sh`. It installs each binary on its platform with the
Homebrew formula that `tools/homebrew-formula.sh` writes for all three, and
publishes them all as a release. Then it pushes the formula to the tap, with
the deploy key in the secret `HOMEBREW_TAP_DEPLOY_KEY`, which may write to
the tap and to nothing else. Run by hand, it does all of that but publish.

`tools/rotate-tap-deploy-key.sh` makes that deploy key and puts it in the
secret. Run it again to replace the key: it deletes the keys it made before
once the new one is in place.

## License

[GNU Affero General Public License v3.0](LICENSE)
