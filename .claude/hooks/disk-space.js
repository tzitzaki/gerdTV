#!/usr/bin/env node
// SessionStart hook: warns when the disk holding the repository runs low, before a build fills it up. Every worktree's
// target/ and app/build/ grow to 10–20 GB, and a disk at 0 bytes failed builds and pushes of every session on the
// machine at once. Below the limit it prints one line Claude Code adds to the session's context, naming the biggest
// build folders (including a target/ in the main folder, which should never be built in), so the session tells the
// owner before it builds. Above the limit it prints nothing and measures nothing (du only runs when needed).
// It never fails a session start: any error ends it silently (exit 0).
// Debug: node .claude/hooks/disk-space.js --limit-gb 1000   (forces the warning)
import { execFileSync } from 'node:child_process';
import { existsSync, readdirSync, statfsSync } from 'node:fs';
import { join } from 'node:path';

const LIMIT_GB = 20; // about one more worktree's full build

try {
  const arg = process.argv.indexOf('--limit-gb');
  const limit = arg > 0 ? Number(process.argv[arg + 1]) : LIMIT_GB;
  const cwd = process.env.CLAUDE_PROJECT_DIR || process.cwd();
  const fs = statfsSync(cwd);
  const freeGb = (fs.bavail * fs.bsize) / 1e9;
  if (freeGb < limit) {
    // The main folder: the first entry of the worktree list (shared by every worktree of the repo).
    const main = execFileSync('git', ['-C', cwd, 'worktree', 'list', '--porcelain'], { encoding: 'utf8' })
      .split('\n')[0]
      .slice('worktree '.length);
    const trees = join(main, '.claude', 'worktrees');
    const roots = [main, ...(existsSync(trees) ? readdirSync(trees).map((n) => join(trees, n)) : [])];
    const folders = roots.flatMap((r) => [join(r, 'target'), join(r, 'app', 'build')]).filter((f) => existsSync(f));
    // Sizes in GB, biggest first (du -s in KiB; a slow or failing du just leaves the list out).
    let biggest = '';
    try {
      biggest = execFileSync('du', ['-s', ...folders], { encoding: 'utf8', timeout: 20000, stdio: ['ignore', 'pipe', 'ignore'] })
        .trim()
        .split('\n')
        .map((l) => l.split('\t'))
        .map(([kib, path]) => [Number(kib) / 1e6, path])
        .sort((a, b) => b[0] - a[0])
        .slice(0, 5)
        .map(([gb, path]) => `${path.slice(main.length + 1) || path} ${gb.toFixed(1)} GB`)
        .join(', ');
    } catch {}
    console.log(
      `Disk low: ${freeGb.toFixed(1)} GB free (warning below ${limit} GB). Tell the owner before building.` +
        (biggest ? ` Biggest build folders: ${biggest}.` : ''),
    );
  }
} catch {
  /* never fail a session start */
}
