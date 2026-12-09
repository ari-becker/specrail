# specrail.dev

The landing page and documentation of specrail, built with
[Astro](https://astro.build) and [Starlight](https://starlight.astro.build),
and served by Cloudflare Pages.

```sh
npm ci
npm run dev       # http://localhost:4321
npm run build     # writes dist/
npm run preview   # serves dist/
```

It needs Node.js 22.23.4 or later; `.nvmrc` names the version Cloudflare
Pages builds with.

## Layout

| Path | What it holds |
| --- | --- |
| `src/pages/index.astro` | The landing page |
| `src/components/` | The landing page's parts: the guardrail drawing that builds as you scroll, with the spec and test written under it, code plates, the title block |
| `src/content/docs/docs/` | The documentation, served under `/docs/` |
| `src/styles/tokens.css` | Colors, fonts and the grid, shared by both |
| `src/styles/landing.css` | The landing page's styles |
| `src/styles/starlight.css` | The docs theme: blueprint in dark mode, whiteprint in light |
| `src/lib/site.ts` | Links, and the version, read from `../build.zig.zon` at build time |
| `public/` | Files served as they are: favicon, Open Graph image, `_headers`, `robots.txt` |

The sidebar is in `astro.config.mjs`. A new docs page needs an entry there.

The docs show made-up specs and references, such as
`specs/auth/login.spec.md`, so the repository's `specrail.toml` excludes
`website/**` from specrail's scan. Every specrail output the docs show was
printed by specrail; when a command's output changes, update the pages that
show it.

## Deploying

The Cloudflare Pages project builds from this repository with these
settings:

| Setting | Value |
| --- | --- |
| Framework preset | Astro |
| Root directory | `website` |
| Build command | `npm run build` |
| Build output directory | `dist` |
| Production branch | `main` |

Pages reads `.nvmrc` from the root directory. The site's version comes from
`build.zig.zon` above it, which Pages checks out with the rest of the
repository. To skip builds for pushes that cannot change the site, set the
project's build watch paths (Settings > Build > Build watch paths) to include
`website/*` and `build.zig.zon`.
