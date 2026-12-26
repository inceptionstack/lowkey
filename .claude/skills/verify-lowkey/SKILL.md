---
name: verify-lowkey
description: Drive the Lowkey installer (install.sh, a terminal wizard that deploys an AI coding agent to AWS) the way a user does, in a tmux terminal, and capture proof. Use to prove a change to install.sh, the packs, the bootstrap or the CloudFormation template works: wizard screens, flags, and a real test deploy.
---

# Verify Lowkey

Lowkey's user surface is `install.sh`: a terminal wizard (gum menus) that checks an AWS account, asks for a pack and a permission profile, shows a review screen, deploys a CloudFormation stack and waits for the EC2 instance to bootstrap. This skill drives it in a real terminal with the helper `scripts/lkv` and keeps the evidence.

Read `features/README.md` next, then the feature file that matches what you changed.

Other surfaces, not mapped here:

- `uninstall.sh`. The owner chose to leave it out (2026-12-19). Never run it for cleanup: its default answer is "remove ALL deployments" in the account.
- The KiroCrew dashboard (web UI behind CloudFront and Cognito) and the agents on a deployed instance.
- Pack installers run on the instance (`packs/<pack>/install.sh`). `scripts/verify-pack` and `docs/manual-testing.md` cover those.

## Launch

There is no server. One run is one tmux session `lkv-<run>` that runs the script, plus one evidence folder.

```bash
LKV=.claude/skills/verify-lowkey/scripts/lkv     # from the repo root
$LKV doctor
$LKV start <run> [-- <install.sh flags>]         # always adds --debug-in-repo
$LKV wait <run> 'Ready\?' 60                     # ready = the first menu is on screen
```

- `<run>` is a new name each time (`wizard-3`, `deploy-pr204`). An existing evidence folder is never reused.
- First run on a machine downloads gum to `~/.lowkey/gum-<version>/` (needs github.com). After that, start to first menu takes about 3 seconds.
- A run with flags that skip the welcome menu (`-y`, `--help`, `--test`) has no `Ready?` screen. Wait for the text the feature file names.
- `lkv start` runs a snapshot of `install.sh` taken at start, with `LOWKEY_TELEMETRY=0` so verification runs stay out of the install statistics.
- Needs: `tmux`, `aws` (logged in), `jq`, `git`, `curl`. The AWS login decides which account the wizard inspects and deploys to.

Teardown of the session: `$LKV stop <run>`.

## Doctor

`$LKV doctor` is read-only. It prints `doctor: OK` or `doctor: NOT OK`. Run it first, and again whenever a run behaves oddly. It checks:

- the checkout is Lowkey and both scripts parse (`bash -n`)
- the tools exist
- the AWS login works, and which identity and region it is
- branch, commit, and whether `origin/<branch>` equals `HEAD`. This matters for deploys: the instance bootstraps from GitHub, not from this checkout
- uncommitted changes: `install.sh` runs from the working tree, but the template and packs deploy from the committed `HEAD`
- live `lkv-*` sessions, and any other `install.sh` on the machine

## Drive

Use option text, not positions. `lkv pick` finds the menu option that starts with the text you give, moves the cursor there, checks it landed, and presses Enter. It refuses text that no option, or more than one option, starts with (`ki` fits both `kirocrew` and `kiro-cli`).

```bash
$LKV pick <run> Continue                       # welcome menu "Ready?"
$LKV wait <run> 'Install mode' 30
$LKV pick <run> Simple                         # or: Advanced
$LKV wait <run> 'Which agent do you want to deploy' 180
$LKV pick <run> claude-code                    # any pack name from packs/registry.yaml
$LKV wait <run> 'Permission profile' 60
$LKV pick <run> personal_assistant             # builder | account_assistant | personal_assistant
$LKV wait <run> 'Ready to deploy\?' 180
```

Other commands:

- `$LKV screen <run> [lines]` prints what the terminal shows now.
- `$LKV keys <run> C-c` sends tmux key names (`Enter`, `Down`, `Up`, `C-c`). To leave a menu, use `C-c`, which cancels the installer. Do not send `Escape`: several menus fall back to their first option when gum fails, and on the review menu the first option is `Deploy`.
- `$LKV type <run> '<text>'` types text and Enter, for the text prompts of advanced mode.
- `$LKV wait-exit <run> [secs]` waits for the script to end and prints `exited <code>`.
- `$LKV status <run>` prints `running` or `exited <code>`.
- `$LKV env <run>` prints the environment name the run chose, once the review screen has shown. The stack is `<env>-stack`. It is the name on the latest review screen: `Change settings (advanced mode)` makes the installer pick a new one.

Stable handles are the header of each menu (`Ready?`, `Install mode`, `Which agent do you want to deploy?`, `Permission profile`, `Ready to deploy?`), the numbered step boxes (`[1/6] Pre-flight checks` ... `[6/6] Done!`; 7 steps in advanced mode), and the review box rows (`Agent`, `Profile`, `Instance`, `Environment`).

Never use fixed sleeps to wait for a screen. `lkv wait` fails at once when the script exits before the text appears, and prints the last screen.

## Evidence

Everything is in `~/.lowkey/verify/<run>/` (override with `LKV_HOME`):

| File | What it is |
| --- | --- |
| `meta.txt` | flags, branch, commit, modified files, start, end, exit code |
| `install.sh` | the exact script that ran |
| `transcript.txt` | the whole terminal session, colours removed (`transcript.raw` has them) |
| `screens/NN-<name>.txt` | screens you saved with `$LKV snap <run> <name>` |
| `launch.sh` | the exact command line the terminal ran |
| `install.log` | the installer's own log: every AWS call with its exit code. Copied from `/tmp/lowkey-install.log` only when its `args:` line and start time are this run's, and closed (`install.log.final`) once the run has ended, so a later installer's log cannot replace it. A run whose flags hold a secret gets no copy: the installer masks the flags in its log |

Proof standards:

- Drive the path a user takes. Do not call functions of `install.sh` directly: `tests/*.sh` do that, and they are unit tests, not proof.
- Snap the action and the result: the menu before the pick, the screen after.
- Check side effects in AWS yourself, with `aws` commands, and save the output next to the screens. The installer's green ticks are its own claim.
- `--test` / `--dry-run` proves only that the script parses and prints a banner. It stops before the welcome screen, makes no AWS call, and is not a dry run of a deploy. With `LOWKEY_TELEMETRY=0` unset it also sends a telemetry beacon.
- The wizard up to the review screen normally makes read-only AWS calls only (see `install.log`), and nothing is deployed before `Deploy` is chosen. Two questions on the way, in simple and in advanced mode, change the account when answered yes: `Rename this AWS account?` (shown when the account name does not start with `Lowkey`; pick `Skip`) and `Request a VPC quota increase (+5) now?` (shown when the VPC quota is full or nearly full; answer no). `features/wizard.md` says how to answer them.
- Screens and logs show the AWS account id, and a KiroCrew deploy prints the dashboard admin password. Do not paste evidence into a pull request without removing them.

## Cleanup

```bash
$LKV stop <run>      # saves install.log, kills only tmux session lkv-<run>, keeps the evidence
$LKV runs            # what is still open
```

- `lkv stop` never deletes evidence. Confirm with `ls ~/.lowkey/verify/<run>/`.
- Kill only sessions you started. Never `tmux kill-server`: other agents use tmux on this machine.
- A run that reached `Deploy` created AWS resources that cost money. Remove them as `features/headless-deploy.md` says, by the exact environment name of your run. Deployments you did not create are not yours to remove.

## Isolation

- One installer at a time per machine. Every installer writes `/tmp/lowkey-install.log`, and `lkv start` refuses to start one while another is live: an lkv run, or an installer someone started as `bash install.sh`. It cannot see an installer that was piped in (`curl ... | bash`), so do not start a run while a person is installing that way on the same machine. Flag-only runs that end in seconds are fine in sequence.
- Every installer run, a cancelled or `--help` run included, also writes a copy of its log to `~/.lowkey/logs/` and keeps only the 20 newest files there. On a machine where a person installs too, verification runs push that person's older saved logs out.
- Runs in different AWS accounts or regions do not share state. Runs in the same account are told apart by environment name (`<pack>-<n>-<4 hex>`), which the installer picks fresh each time.
- The account is shared with live deployments. Read the review screen before any deploy.

## Helpers

`scripts/lkv` is the only helper. `$LKV help` lists every command. It is plain bash over tmux, and it finds the repo root from its own location.

## Keeping this current

When the wizard changes, update the feature files in the same pull request. If the pstack plugin is installed, `/pstack:maintain-verification-skill` does that walk for you.
