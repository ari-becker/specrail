// @ts-check
import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';
import { sidebar } from './src/lib/sidebar.mjs';
import { satteri } from '@astrojs/markdown-satteri';
import { externalLinks } from './src/lib/external-links.mjs';

const github = 'https://github.com/ari-becker/specrail';

// https://astro.build/config
export default defineConfig({
	site: 'https://specrail.dev',
	trailingSlash: 'ignore',
	markdown: { processor: satteri({ hastPlugins: [externalLinks] }) },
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
			sidebar,
			components: {
				// Readies each docs page for paper while it prints
				Head: './src/components/DocsHead.astro',
			},
			// Each docs page links to its Markdown copy
			routeMiddleware: './src/routeData.ts',
		}),
	],
});
