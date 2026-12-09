// @ts-check
import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';

const github = 'https://github.com/ari-becker/specrail';

// https://astro.build/config
export default defineConfig({
	site: 'https://specrail.dev',
	trailingSlash: 'ignore',
	integrations: [
		starlight({
			title: 'specrail',
			description:
				'specrail keeps natural-language specs linked to the tests that prove them: spec-driven development, on guardrails, for coding agents and humans alike.',
			logo: {
				dark: './src/assets/logo-dark.svg',
				light: './src/assets/logo-light.svg',
				alt: '',
			},
			favicon: '/favicon.svg',
			head: [
				{ tag: 'meta', attrs: { property: 'og:image', content: 'https://specrail.dev/og.png' } },
				{ tag: 'meta', attrs: { property: 'og:image:width', content: '1200' } },
				{ tag: 'meta', attrs: { property: 'og:image:height', content: '630' } },
				{ tag: 'meta', attrs: { name: 'theme-color', content: '#0a2246' } },
			],
			social: [{ icon: 'github', label: 'GitHub', href: github }],
			editLink: { baseUrl: `${github}/edit/main/website/` },
			customCss: [
				'@fontsource/barlow/400.css',
				'@fontsource/barlow/500.css',
				'@fontsource/barlow/600.css',
				'@fontsource/barlow/400-italic.css',
				'@fontsource/barlow-condensed/500.css',
				'@fontsource/barlow-condensed/600.css',
				'@fontsource/barlow-condensed/700.css',
				'@fontsource/ibm-plex-mono/400.css',
				'@fontsource/ibm-plex-mono/500.css',
				'./src/styles/tokens.css',
				'./src/styles/starlight.css',
			],
			sidebar: [
				{
					label: 'Start here',
					items: [
						{ label: 'Introduction', slug: 'docs' },
						{ label: 'Installation', slug: 'docs/installation' },
						{ label: 'Quick start', slug: 'docs/quick-start' },
					],
				},
				{
					label: 'Guides',
					items: [
						{ label: 'Writing specs', slug: 'docs/guides/writing-specs' },
						{ label: 'References and citations', slug: 'docs/guides/references' },
						{ label: 'Status and metadata', slug: 'docs/guides/status' },
						{ label: 'Changing specs safely', slug: 'docs/guides/refactoring' },
						{ label: 'Working with agents', slug: 'docs/guides/agents' },
						{ label: 'Continuous integration', slug: 'docs/guides/ci' },
						{ label: 'Platforms', slug: 'docs/guides/platforms' },
						{ label: 'Claims for agent fleets', slug: 'docs/guides/claims' },
						{ label: 'Editors', slug: 'docs/guides/editors' },
					],
				},
				{
					label: 'Reference',
					items: [
						{ label: 'Commands', slug: 'docs/reference/commands' },
						{ label: 'specrail.toml', slug: 'docs/reference/configuration' },
						{ label: 'Spec format', slug: 'docs/reference/spec-format' },
						{ label: 'Output and exit status', slug: 'docs/reference/output' },
					],
				},
			],
		}),
	],
});
