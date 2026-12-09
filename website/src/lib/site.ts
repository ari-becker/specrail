import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

export const GITHUB_URL = 'https://github.com/ari-becker/specrail';
export const RELEASES_URL = `${GITHUB_URL}/releases`;

/**
 * The version of specrail in build.zig.zon, at the root of the repository
 * this site is built from. The release workflow publishes the version that
 * file names, so it is the latest release once that release is tagged.
 */
function readVersion(): string {
	const zon = readFileSync(resolve(process.cwd(), '..', 'build.zig.zon'), 'utf8');
	const match = zon.match(/\.version\s*=\s*"([^"]+)"/);
	if (!match) throw new Error('build.zig.zon has no .version');
	return match[1];
}

export const VERSION = readVersion();
