# Developing specrail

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
Homebrew formula that `tools/homebrew-formula.sh` writes for all three. For
Windows on amd64 and arm64 it runs the tests, builds a binary with
`tools/package-zip.sh`, and installs it with winget from the manifests that
`tools/winget-manifests.sh` writes for both. It publishes them all as a
release. Then it pushes the formula to the tap, with the deploy key in the
secret `HOMEBREW_TAP_DEPLOY_KEY`, which may write to the tap and to nothing
else, and proposes the manifests to winget with `tools/winget-submit.sh`. Run
by hand, it does all of that but publish.

`tools/rotate-tap-deploy-key.sh` makes that deploy key and puts it in the
secret. Run it again to replace the key: it deletes the keys it made before
once the new one is in place.

winget's packages are manifests in
[microsoft/winget-pkgs](https://github.com/microsoft/winget-pkgs), so each
version reaches winget as a pull request there, which Microsoft checks and
merges. It comes from a fork of that repository, with the token in the secret
`WINGET_TOKEN`, both of the same GitHub account:

```sh
gh repo fork microsoft/winget-pkgs --clone=false
gh secret set WINGET_TOKEN --repo ari-becker/specrail  # asks for the token
```

The token is a [classic one](https://github.com/settings/tokens/new?scopes=public_repo&description=specrail+winget)
with the scope `public_repo` alone: GitHub lets no other kind open a pull
request in a repository its owner has no part in. It can write to every
public repository the account can, so give it an expiry date, and replace it
by setting the secret again. The first pull request of an account waits until
its owner accepts Microsoft's contributor license agreement, in a comment that
a bot there asks for. If the job fails, run it again: it leaves alone a
version that winget has, or that an open pull request proposes. Until winget
merges the first version, it proposes no other: to have winget start from a
later one, change the open pull request.
