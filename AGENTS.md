# For agents working on this repo

Lowkey is a bash installer (`install.sh`), a CloudFormation template (`deploy/cloudformation/`), a bootstrap script (`deploy/bootstrap.sh`) and agent packs (`packs/<pack>/`). The unit tests are `tests/test-*.sh`, `packs/<pack>/test.sh` and `packs/test-packs.sh`; `scripts/pre-commit` runs them all.

Unit tests are not proof that a change works for a user. Before you report a change as done, use the verification skill that covers it and put what it showed in the pull request.

## Verification skills

| You changed | Use | What it does |
| --- | --- | --- |
| `install.sh`, a pack, `deploy/bootstrap.sh`, or the CloudFormation template | [`verify-lowkey`](.claude/skills/verify-lowkey/SKILL.md) | Drives the installer in a tmux terminal the way a user does (wizard, flags, a real test deploy) and keeps the evidence. Start with its `features/README.md`. |
| `packs/kirocrew/webui-auth-edge/` (the dashboard sign-in gate), its lock file, or the Cognito callback settings in the templates | [`verify-signin-gate`](.claude/skills/verify-signin-gate/SKILL.md) | Runs the real sign-in handler over every request in a bounded grammar and checks five security promises. About 45 seconds: `.claude/skills/verify-signin-gate/check/run.sh` |

Rules that come with them:

- A wizard or flag change needs a `verify-lowkey` run of the matching feature file. A change to what gets deployed needs the headless deploy recipe, and you remove the test deployment you created, by its exact environment name.
- Never use `uninstall.sh` to clean up a test deployment. Its default answer removes every Lowkey deployment in the account.
- A change to the sign-in gate needs a passing `run.sh` and a passing `check/mutants.sh`. If the check fails, fix the change. Do not weaken the check to make it pass.
- When you change behavior a skill describes (a menu, a flag, a promise of the gate), update the skill in the same pull request.
