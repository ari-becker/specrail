// The story that § 1 and § 2 of the landing page tell in steps, and which parts
// of its figures show at each. Steps are numbered through the whole story, so
// § 2.1 is step 4. ScrollyGuardrail tells it, and GuardrailDrawing draws it.

export type Section = 1 | 2;
type Step = {
	section: Section;
	title: string;
	body: string;
	/** What the drawing shows at the step, for a still of it. */
	drawing: string;
};
export const steps: Step[] = [
	{
		section: 1,
		title: 'Agents are forgetful in large codebases',
		body: "A million lines won't fit in one context window, so an agent reads only a few files at a time. As work goes on and its context fills, what was asked gets pushed out and forgotten.",
		drawing: 'The road ahead of the car is lost in low cloud',
	},
	{
		section: 1,
		title: 'Specs help agents remember',
		body: 'A spec writes down what the system is supposed to do. An agent reads only the spec it is working on and the code that spec governs, not the whole codebase. In later, clean contexts, the agent can read the spec again, without asking the user.',
		drawing: 'The cloud has lifted, and a guide sign shows the way',
	},
	{
		section: 1,
		title: 'But then specs drift',
		body: "Requirements change, and the tests and the code have to change too. When requirements are written in advance, it's not clear whether they've all been implemented. When requirements are removed, it's not clear which tests and code can be cleaned up. The tests keep passing, and the spec drifts away.",
		drawing: 'The guide sign is out of date, and tilts toward the edge',
	},
	{
		section: 2,
		title: 'Write the requirements',
		body: 'Spec files end in <code>.spec.md</code> under <code>specs/</code>, and each requirement is a numbered section that says what the product MUST do. <code>specrail check</code> rejects a spec that breaks this convention.',
		drawing: 'Two rail panels stand ahead of the car, § 1 and § 2, dashed while they are planned',
	},
	{
		section: 2,
		title: 'Verify them in tests',
		body: 'Build them, and write their tests. A one-line comment above each test names the requirement it verifies. specrail reads only the comments, so any language and any test runner will do. Then remove the planned status from the spec, and <code>specrail check</code> counts the requirements as done.',
		drawing: 'Both panels are built, and each stands on a post: its test',
	},
	{
		section: 2,
		title: 'Catch the drift',
		body: 'When a requirement is removed, its tests are left behind. Each reference names a requirement by its title as well as its number, so <code>specrail check</code> fails even when another requirement takes that number. Run the check in CI, and no change merges while a test claims a requirement that is gone.',
		drawing: "A planned § 2 has taken the old one's place, and the post left under it is marked as a stale test",
	},
	{
		section: 2,
		title: 'Clean up',
		body: 'Update or delete what the check names, in the tests and in the code, and it passes again. New requirements stay planned until they are built and verified.',
		drawing: 'The stale post is gone: § 1 stands on its post, and § 2 is planned',
	},
];

/** The step at which each part of the story happens. */
export const at = {
	focus: 2, // a spec reminds the agent; the cloud lifts and a guide sign goes up
	drift: 3, // requirements change and the code does not follow; the guide sign goes out of date
	panels: 4, // the spec is written with specrail: two requirements, planned
	posts: 5, // their tests are written, and the planned status comes out
	swap: 6, // § 2 Remember me comes out, a planned § 2 Stay signed in takes its number, and check finds its old test stale
	cleaned: 7, // the stale test is deleted
};
export const LAST = steps.length;

/** The step each section ends at. */
export const finishedAt: Record<Section, number> = { 1: at.drift, 2: at.cleaned };

/**
 * A part of a figure shown from one step to another, apart from the steps in
 * `except`: its attributes, and its class at the step the figure is at.
 */
export type Shown = (from: number, to?: number, except?: number[]) => { attrs: Record<string, string | number | undefined>; state: string };

/**
 * The parts of a section's figure, which is at `step` as the page loads. In
 * the pinned figure src/lib/scrolly.ts moves them on from there, by the steps
 * in their attributes. A `still` stays as it is, and its parts have none.
 */
export const partsOf =
	(section: Section, step: number, still = false): Shown =>
	(from, to = LAST, except = []) => {
		const on = (n: number) => n >= from && n <= to && !except.includes(n);
		return {
			attrs: still
				? {}
				: {
						'data-from': from,
						'data-to': to,
						'data-except': except.length > 0 ? except.join(' ') : undefined,
						// Without JavaScript, the figure shows how the section ends
						'data-nojs': on(finishedAt[section]) ? 'shown' : 'hidden',
					},
			state: step < from ? 'is-before' : step > to ? 'is-after' : on(step) ? 'is-shown' : '',
		};
	};
