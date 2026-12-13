// @ts-check
// A Sätteri hast plugin that makes every link in the docs content that leaves
// the site open in a new tab, written into the HTML at build time.
//
// A link leaves the site when its href is an absolute http(s) URL: the site
// links to its own pages by path, so this holds on whatever host it is served
// from, production, a preview build, or localhost.

/**
 * A hast plugin as @astrojs/markdown-satteri takes it, typed from that package
 * since it brings its own copy of satteri.
 * @typedef {NonNullable<NonNullable<Parameters<typeof import('@astrojs/markdown-satteri').satteri>[0]>['hastPlugins']>[number]} HastPlugin
 */

/** @type {HastPlugin} */
export const externalLinks = {
	name: 'external-links',
	element: {
		filter: ['a'],
		visit(node, ctx) {
			const href = node.properties?.href;
			if (typeof href !== 'string' || !/^https?:\/\//.test(href)) return;
			ctx.setProperty(node, 'target', '_blank');
			ctx.setProperty(node, 'rel', ['noopener', 'noreferrer']);
		},
	},
};
