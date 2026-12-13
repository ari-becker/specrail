// @ts-check
// Expressive Code options for the docs' code blocks. They live here rather
// than in astro.config.mjs because the <Code> component cannot use options
// that hold functions, as the colors below do.
import { defineEcConfig, InlineStyleAnnotation } from '@astrojs/starlight/expressive-code';

/** A code block color for each theme: the blueprint in dark mode, paper in light. */
const ink =
	(/** @type {string} */ dark, /** @type {string} */ light) =>
	(/** @type {{ theme: { type: string } }} */ { theme }) =>
		theme.type === 'dark' ? dark : light;
const hairline = ink('rgba(169, 201, 242, 0.22)', 'rgba(22, 63, 127, 0.18)');

/**
 * specrail colors its diagnostics in a terminal: the location in bold, then
 * the severity in red, yellow or cyan. This colors the same lines in the
 * docs' text blocks, with each theme's own terminal red, yellow and cyan.
 */
const severityColors = {
	error: ['#ff7b72', '#cf222e'],
	warning: ['#d29922', '#9a6700'],
	note: ['#39c5cf', '#1b7c83'],
};
const diagnostic = /^(\S+?:\d+:\d+:) (error|warning|note):/;

/** @type {import('@astrojs/starlight/expressive-code').ExpressiveCodePlugin} */
const specrailDiagnostics = {
	name: 'specrail-diagnostics',
	hooks: {
		postprocessAnalyzedCode: ({ codeBlock }) => {
			if (codeBlock.language !== 'text') return;
			for (const line of codeBlock.getLines()) {
				const match = diagnostic.exec(line.text);
				if (!match) continue;
				const [, location, severity] = match;
				line.addAnnotation(
					new InlineStyleAnnotation({ bold: true, inlineRange: { columnStart: 0, columnEnd: location.length } }),
				);
				const start = location.length + 1;
				const inlineRange = { columnStart: start, columnEnd: start + severity.length };
				severityColors[/** @type {keyof typeof severityColors} */ (severity)].forEach((color, styleVariantIndex) =>
					line.addAnnotation(new InlineStyleAnnotation({ color, styleVariantIndex, inlineRange })),
				);
			}
		},
	},
};

export default defineEcConfig({
	plugins: [specrailDiagnostics],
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
