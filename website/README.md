# specrail.dev

The landing page and documentation of specrail, built with
[Astro](https://astro.build) and [Starlight](https://starlight.astro.build),
and served by Cloudflare Workers.

```sh
npm ci
npm run dev       # http://localhost:4321
npm run check     # type-checks the site
npm run build     # type-checks, then writes dist/
npm run preview   # serves dist/
```

It needs Node.js 22.23.4 or later; `.nvmrc` names the version Cloudflare
builds with. The Website workflow (`.github/workflows/website.yml`) runs
`npm ci` and `npm run build` on every pull request and push to `main` that
changes `website/` or `build.zig.zon`.

## Layout

| Path | What it holds |
| --- | --- |
| `src/pages/index.astro` | The landing page |
| `src/components/` | The landing page's parts: the scroll stages of § 1 and § 2 (the guardrail drawing, with the spec and test written under it), code plates, the title block |
| `src/lib/story.ts` | The steps that the scroll stages tell, and which parts of the drawing show at each |
| `src/content/docs/docs/` | The documentation, served under `/docs/` |
| `src/styles/tokens.css` | Colors, fonts and the grid, shared by both |
| `src/styles/landing.css` | The landing page's styles |
| `src/styles/starlight.css` | The docs theme: blueprint in dark mode, whiteprint in light and on paper |
| `src/components/DocsHead.astro`, `src/lib/docs-print.ts` | Starlight's `<head>`, with the script that readies a docs page for printing |
| `src/lib/site.ts` | Links, and the version, read from `../build.zig.zon` at build time |
| `src/lib/sidebar.mjs` | The docs sidebar, which `llms.txt` lists in the same order |
| `src/lib/snippets.ts` | Code blocks the docs fill in with the version |
| `src/lib/agent-markdown.ts`, `src/pages/[...slug].md.ts`, `src/pages/llms*.txt.ts` | The docs as Markdown, for agents |
| `public/` | Files served as they are: favicon, Open Graph image, `_headers`, `robots.txt` |

The sidebar is in `src/lib/sidebar.mjs`. A new docs page needs an entry
there, or the build fails.

## Small screens

§ 1 and § 2 of the landing page pin a stage under the header while the reader
scrolls through its steps. A phone, either way up, has no room for one, and
neither has a window 600 pixels tall or less. There, nothing is pinned: the
steps follow one another down the page, each with a still of the figure at
that step. Both are always in the page, with the same captions, and
`scrolly.css` shows one or the other, so the stills need no JavaScript. A
component in a stage takes the step as `still` to draw one.

## Printing

On paper the site is a whiteprint, ink on white, whatever the screen shows:
`tokens.css` turns the landing page's tokens to ink in `@media print`, and
the docs print in their light theme, which `docs-print.ts` switches to while
a page prints, since Expressive Code's code blocks follow the theme.

The landing page prints as a document. Each scroll stage prints as it does
without JavaScript: the captions as a list, then the figure as the section
ends (the parts marked `data-nojs="shown"`). The stills of small screens are
`@media screen`, so paper never shows them. Buttons, copy buttons and
navigation are left out, and every
tab's panel prints under its label, on the landing page and in the docs. A
part meant for only one medium takes the class `screen-only` or
`print-only`.

To check a change, print to PDF from the browser, in the dark theme too.

## The docs, for agents

Every docs page is also built as Markdown, at its path with `.md`:
`/docs/quick-start.md` beside `/docs/quick-start/`. `/llms.txt` lists them,
and `/llms-full.txt` holds them all in one file. Each HTML page links to its
copy with `<link rel="alternate" type="text/markdown">`, and `_headers`
names the HTML page as each copy's canonical URL.

The copies are made from the pages' MDX, which `src/lib/agent-markdown.ts`
turns into plain Markdown: it knows the components the docs use (`Steps`,
`FileTree`, `Tabs`, `LinkCard`, `Code` and asides). A page that uses any
other component fails the build, naming the page and the line, until
`agent-markdown.ts` learns to write it as Markdown.

The docs show made-up specs and references, such as
`specs/auth/login.spec.md`, so the repository's `specrail.toml` excludes
`website/**` from specrail's scan. Every specrail output the docs show was
printed by specrail; when a command's output changes, update the pages that
show it.

## Deploying

The site is served by Cloudflare Workers as static assets, with no Worker
code: `wrangler.jsonc` tells wrangler to upload `dist/`. A Worker connected
to this repository with Workers Builds (Settings > Builds) builds and
deploys it with these settings:

| Setting | Value |
| --- | --- |
| Root directory | `website` |
| Build command | `npm run build` |
| Deploy command | `npx wrangler deploy` |
| Production branch | `main` |

The Worker's name in the dashboard must match `name` in `wrangler.jsonc`,
`specrail`. Point `specrail.dev` at it under Settings > Domains & Routes.

Workers Builds reads `.nvmrc` from the root directory, and runs the wrangler
version in `package-lock.json`. The site's version comes from
`build.zig.zon` above the root directory, which Workers Builds checks out
with the rest of the repository. To skip builds for pushes that cannot
change the site, set the Worker's build watch paths (Settings > Build >
Build watch paths) to include `website/*` and `build.zig.zon`.

`public/_headers` sets the response headers, and pages that do not exist get
`404.html` with status 404. To check them before deploying, serve the build
as Cloudflare will:

```sh
npm run build
npx wrangler dev   # http://localhost:8787
```
