# specrail
Spec-driven-development, on guardrails, for coding agents and humans alike

specrail keeps natural-language specs linked to the tests that prove them.
Requirements live in numbered sections of Markdown files. A test names the
requirement it verifies in a one-line comment. `specrail check` fails while
any finished requirement has no test, or while any comment no longer matches
the section it names. That gives an agent a signal to work against: a check
that passes only once the spec is covered.

The documentation is at [specrail.dev/docs](https://specrail.dev/docs/).

## A spec and its test

specrail is specified with specrail. This section of
[`specs/cli/init.spec.md`](specs/cli/init.spec.md):

```markdown
## § 1.1 Create config

`specrail init` MUST create `specrail.toml` in the working directory with
`spec_root = "specs"`, and MUST create the `specs` directory when it does not
exist.
```

is verified by this test in [`src/commands/init.zig`](src/commands/init.zig):

```zig
// specrail: verifies specs/cli/init.spec.md § 1.1 Create config
test "init creates specrail.toml and the spec root" {
    ...
}
```

The comment is the whole link. If the section is renumbered or retitled,
`specrail check` reports the reference as stale, and `specrail mv` or
`specrail fmt` rewrites it. [`specs/`](specs) is the full specification of
specrail.

## Getting started

On macOS or Linux:

```sh
brew install ari-becker/specrail/specrail
```

On Windows:

```powershell
winget install specrail.specrail
```

[Installation](https://specrail.dev/docs/installation/) also covers the
Debian package, release binaries and building from source. Then, in the root
of a git repository:

```sh
specrail init        # creates specrail.toml and specs/root.spec.md
specrail check       # passes: there is nothing to cover yet
```

The [quick start](https://specrail.dev/docs/quick-start/) goes on from there.

## Learn more

- [Writing specs](https://specrail.dev/docs/guides/writing-specs/) and [linking tests to them](https://specrail.dev/docs/guides/references/)
- [Changing specs safely](https://specrail.dev/docs/guides/refactoring/): `fmt`, `mv`, `swap` and `rm` rewrite every line that names what they change
- [Working with agents](https://specrail.dev/docs/guides/agents/): the skill compiled into the binary, and `specrail context`
- [Continuous integration](https://specrail.dev/docs/guides/ci/)
- [The judge](https://specrail.dev/docs/guides/judge/): a model asked whether tests still check what their requirements say
- [Platforms](https://specrail.dev/docs/guides/platforms/): a test from each platform a product ships on
- [Claims](https://specrail.dev/docs/guides/claims/): fleets of agents picking work from the same specs
- [Editors](https://specrail.dev/docs/guides/editors/): the language server
- [Commands](https://specrail.dev/docs/reference/commands/) and [`specrail.toml`](https://specrail.dev/docs/reference/configuration/)

## Developing specrail

`zig build test` runs the tests, then `specrail check` on this repository.
[`DEVELOPING.md`](DEVELOPING.md) covers lint, the language server tests,
fuzzing, CI and releases.

## License

[GNU Affero General Public License v3.0](LICENSE)
