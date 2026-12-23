// The docs sidebar, in order. astro.config.mjs gives it to Starlight, and
// llms.txt lists the pages in the same groups and order.

export const sidebar = [
	{
		label: 'Start here',
		items: [
			{ label: 'Introduction', slug: 'docs' },
			{ label: 'Why spec-driven development', slug: 'docs/why' },
			{ label: 'Installation', slug: 'docs/installation' },
			{ label: 'Quick start', slug: 'docs/quick-start' },
		],
	},
	{
		label: 'Guides',
		items: [
			{ label: 'Writing specs', slug: 'docs/guides/writing-specs' },
			{ label: 'Linking tests to specs', slug: 'docs/guides/references' },
			{ label: 'Tracking progress', slug: 'docs/guides/status' },
			{ label: 'Changing specs safely', slug: 'docs/guides/refactoring' },
			{ label: 'Best practices and anti-patterns', slug: 'docs/guides/best-practices' },
			{ label: 'Working with agents', slug: 'docs/guides/agents' },
			{ label: 'Continuous integration', slug: 'docs/guides/ci' },
			{ label: 'The judge', slug: 'docs/guides/judge' },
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
			{ label: 'Diagnostic codes', slug: 'docs/reference/codes' },
			{ label: 'Glossary', slug: 'docs/reference/glossary' },
			{ label: 'Privacy', slug: 'docs/privacy' },
		],
	},
	{
		label: 'Case studies',
		items: [{ label: 'specrail, judged by specrail', slug: 'docs/case-studies/self-judge' }],
	},
];
