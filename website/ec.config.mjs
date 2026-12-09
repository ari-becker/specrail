// @ts-check
// Expressive Code options for the docs' code blocks. They live here rather
// than in astro.config.mjs because the <Code> component cannot use options
// that hold functions, as the colors below do.
import { defineEcConfig } from '@astrojs/starlight/expressive-code';

/** A code block color for each theme: the blueprint in dark mode, paper in light. */
const ink =
	(/** @type {string} */ dark, /** @type {string} */ light) =>
	(/** @type {{ theme: { type: string } }} */ { theme }) =>
		theme.type === 'dark' ? dark : light;
const hairline = ink('rgba(169, 201, 242, 0.22)', 'rgba(22, 63, 127, 0.18)');

export default defineEcConfig({
	themes: ['github-dark-default', 'github-light-default'],
	styleOverrides: {
		borderRadius: '2px',
		borderColor: ink('rgba(169, 201, 242, 0.3)', 'rgba(22, 63, 127, 0.25)'),
		codeBackground: ink('#061631', '#fffdf6'),
		codeFontFamily: "'IBM Plex Mono', ui-monospace, monospace",
		uiFontFamily: "'Barlow', system-ui, sans-serif",
		frames: {
			shadowColor: 'transparent',
			editorBackground: ink('#061631', '#fffdf6'),
			terminalBackground: ink('#061631', '#fffdf6'),
			editorTabBarBackground: ink('#081c3b', '#f2eee4'),
			editorTabBarBorderBottomColor: hairline,
			editorActiveTabBackground: ink('#061631', '#fffdf6'),
			editorActiveTabForeground: ink('#c6d8ef', '#2b3a52'),
			editorActiveTabIndicatorTopColor: ink('#ffc83d', '#1f56ad'),
			terminalTitlebarBackground: ink('#081c3b', '#f2eee4'),
			terminalTitlebarForeground: ink('#8ca8cc', '#4f5f78'),
			terminalTitlebarBorderBottomColor: hairline,
		},
	},
});
