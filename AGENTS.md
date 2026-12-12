# Local OpenWhispr updates

When asked to update this project, run `bash scripts/update-local-linux.sh`
from this checkout. The updater fetches upstream `origin/main` and merges
it into `local/enhanced-dictation` in a detached worktree. It runs the Linux
checks and builds with Bun, then advances the local branch and stages the
new build for the next launch. Use Node.js 24 for Electron's native tooling
and `npm ci` for the upstream npm lockfile.

If the merge conflicts, report the affected files from the updater output
and leave the branch and active build alone. Review test or build failures
before retrying. Keep the user's OpenWhispr profile outside Git and preserve
it across updates. The GitHub fork is the push destination for the feature
branch. Push when requested.

On this machine, the operational setup and rollback steps are in
`~/docs/openwhispr-dictation.md`.
