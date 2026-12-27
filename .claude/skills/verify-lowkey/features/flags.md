# Flags

A user can pass flags to pre-answer the wizard or to ask for help. The installer prints its usage for `--help`, a test banner for `--test`, and refuses a flag that lacks its value or names something that does not exist, with a message and exit code 1.

## Sub-features

- `flags-help` prints `Usage: install.sh [OPTIONS]`, every flag, and examples. Exit code 0.
- `flags-test` prints `🧪 TEST MODE — no AWS resources will be created` and `Installer downloaded and parsed successfully.` Exit code 0.
- `flags-missing-value` refuses a flag without its value, for example `--pack requires a pack name`. Exit code 1.
- `flags-unknown-pack` refuses a pack that is not in the registry: `Pack '<name>' not found.` Exit code 1.
- `flags-bad-size` refuses an instance size the profile may not use. Exit code 1.
- `flags-codex-region` with `-y` in a region outside the US, `--pack troika` stops in the pre-flight checks with `Nothing was built. To accept that, add: --codex-region us-east-1`. Exit code 1.

## How to get to it (user POV)

- Run `curl -sfL install.lowkey.run | bash -s -- <flags>`.
- Run `bash install.sh <flags>` from a checkout.

## Driving it with lkv

Preconditions:

- Baseline of `README.md`. These recipes create no AWS resources. Each ends within seconds.

- **Help.** Run `$LKV start help-1 -- --help` then `$LKV wait-exit help-1 30`. It prints `exited 0`. `~/.lowkey/verify/help-1/transcript.txt` (after `$LKV stop help-1`) starts with `Usage: install.sh [OPTIONS]` and lists every flag of the argument parser in `install.sh`.
- **Test mode.** Run `$LKV start test-1 -- --test` then `$LKV wait-exit test-1 60`. It prints `exited 0`, and `$LKV screen test-1 8` shows the `TEST MODE` box and `✓ Exit code 0.` The same holds for `--dry-run`.
- **Missing value.** Run `$LKV start bad-1 -- --pack` then `$LKV wait-exit bad-1 30`. It prints `exited 1`, and the transcript has `--pack requires a pack name`.
- **Unknown pack.** Run `$LKV start bad-2 -- -y --pack nosuchpack` then `$LKV wait-exit bad-2 120`. It prints `exited 1`, and the screen shows `Pack 'nosuchpack' not found.` This one runs the pre-flight checks first.
- **Size the profile may not use.** Run `$LKV start bad-3 -- -y --pack claude-code --profile personal_assistant --instance-type m7g.4xlarge` then `$LKV wait-exit bad-3 120`. It prints `exited 1`, and the transcript has `is only offered with --profile builder`.
- **Proof.** For each run, `$LKV snap <run> end` before `$LKV stop <run>`. The proof is the exit code in `meta.txt` plus the message in `transcript.txt`.

## Gotchas

- `--test` stops before the welcome screen. It does not walk the wizard and makes no AWS call, so it proves nothing about a deploy. Use `wizard.md` or `headless-deploy.md` for that.
- An unknown flag is ignored silently (`*) shift ;;` in the argument parser). `--pak claude-code` starts the full wizard. Do not read "no error" as "flag accepted".
- A flag error can exit before the screen draws. Use `$LKV wait-exit`, not `$LKV wait`, for runs that are meant to fail.
- A failed run writes a saved log copy to `~/.lowkey/logs/install-<date>-<pid>.log` and prints its path. That folder is the installer's, not the harness's.
- The harness adds `--debug-in-repo` to every run. The `args:` line of `install.log` shows it.
