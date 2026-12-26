# Lowkey verification map

This directory is the maintained source for verifying what a user sees of Lowkey's installer. Read this index before driving, then use the matching feature file as the recipe.

## Baseline preconditions

- Work from the repo root. `LKV=.claude/skills/verify-lowkey/scripts/lkv`.
- `$LKV doctor` prints `doctor: OK`.
- No other installer is running on the machine (`doctor` says so).
- The AWS login is for an account where test deploys are allowed. Recipes that create resources say so in their first line.
- Use a new `<run>` name for each run.

## Driving conventions

- Start every recipe with `$LKV start`. Never attach to a session another run started.
- Pick menu options by their text with `$LKV pick`. Never count arrow presses.
- Wait for screens with `$LKV wait`. Never sleep a fixed time.
- Treat every command as literal. Keep flags and quoted text unchanged.
- End every recipe with `$LKV stop <run>`, after the last snap.

## Proof and skip reporting

- Capture the action and the result, not only the last screen: `$LKV snap <run> <name>` before and after.
- A wizard proof includes the screens and `transcript.txt`.
- A flag proof includes the exit code from `$LKV wait-exit` and the last screen.
- A deploy proof includes the installer's exit code, the stack status read with `aws`, and a command run on the instance.
- Record the feature id (the short ids under `Sub-features`) with each artifact.
- Report a path you could not reach with the command you tried and the reason. Do not report it as verified through another path.

## Feature entry contract

Each feature file has an H1 title, one paragraph on what the user sees, then exactly four H2 sections in this order: `Sub-features`, `How to get to it (user POV)`, `Driving it with lkv`, `Gotchas`.

## Features

- [Wizard to review](./wizard.md) covers the interactive path: welcome, install mode, pre-flight checks, pack and profile menus, the review box, and cancel. Creates nothing.
- [Flags](./flags.md) covers `--help`, `--test`, and flags the installer refuses. Creates nothing.
- [Headless deploy](./headless-deploy.md) covers `-y` with a pack and profile: a real stack, bootstrap, the completion screen, and removal of the test deployment. Costs money.

## Proved on

2026-12-19, commit `d9317cd`, a shared test account, `us-east-1`: all three features, one run each or more. Evidence: `~/.lowkey/verify/review-cancel-1`, `flags-*-1`, `deploy-1`.
