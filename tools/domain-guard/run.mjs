import { execFileSync } from 'node:child_process';
import path from 'node:path';

const here = import.meta.dirname;

execFileSync(process.execPath, [path.join(here, 'build.mjs')], { stdio: 'inherit' });

const SUITES = [
  'selection', 'scanconfig', 'excludepolicy', 'selectiondiff', 'treestate', 'rootexpansion',
  'resultmerge', 'extfilter', 'formatduration', 'formatmtime', 'formatsize', 'treemapviewport',
  'querytokens', 'similarlist', 'searchseqgate', 'quicklauncherpolicy', 'quicksessionstate', 'hotkeyrecorder',
  'recentsearchhistory', 'multiselectmodel',
];

for (const name of SUITES) {
  await import(`file:///${path.join(here, 'cases', `${name}.test.ts`).replace(/\\/g, '/')}`);
}

const { report } = await import(`file:///${path.join(here, 'harness.ts').replace(/\\/g, '/')}`);
const failed = report();
process.exit(failed === 0 ? 0 : 1);
