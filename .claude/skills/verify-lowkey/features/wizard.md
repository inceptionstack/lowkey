# Wizard to review

A user who runs the installer with no flags is walked through a welcome box, an install-mode menu, pre-flight checks of the AWS account, a pack menu and a profile menu, and lands on a review box that lists what will be deployed. Until `Deploy` is chosen, nothing is created.

## Sub-features

- `wizard-welcome` shows the welcome box and the `Ready?` menu (`Continue`, `Learn more`, `Quit`).
- `wizard-mode` offers `Simple` and `Advanced`.
- `wizard-preflight` prints step `[1/6] Pre-flight checks`: gum, AWS CLI, identity, account, region, branch, Bedrock access.
- `wizard-pack` lists every pack of `packs/registry.yaml` under `Which agent do you want to deploy?`.
- `wizard-profile` lists `builder`, `account_assistant`, `personal_assistant` under `Permission profile`.
- `wizard-review` prints step `[3/6] Review & confirm` and a box with `Agent`, `Profile`, `Instance`, `Region`, `VPC`, `Security`, `Environment`.
- `wizard-codex-region` adds a `Codex region` row to the review box when Codex runs on Bedrock (`troika`, or `kirocrew` with Codex). On a machine outside the US the wizard first asks `Send Codex prompts and answers to us-east-1?`, with No preselected; No ends it with `Nothing was built.` and exit code 0.
- `wizard-cancel` ends the wizard on Ctrl-C with `✗ Cancelled` and exit code 130, with nothing created.
- `wizard-quit` ends it from the welcome menu with `No resources created. Re-run when ready.` and exit code 0.

## How to get to it (user POV)

- Run `curl -sfL install.lowkey.run | bash` in a terminal or AWS CloudShell.
- Run `bash install.sh` from a checkout. The harness uses this one, with `--debug-in-repo`.
- Choose `Change settings (advanced mode)` on the review screen to go through the same steps in advanced mode.

## Driving it with lkv

Preconditions:

- Baseline of `README.md`. This recipe creates no AWS resources and costs nothing.

- **Start.** Run `$LKV start wizard-1` then `$LKV wait wizard-1 'Ready\?' 60`. The welcome box `Lowkey Agent Installer` and the menu `Ready?` are on screen. Run `$LKV snap wizard-1 welcome`.
- **Continue.** Run `$LKV pick wizard-1 Continue` then `$LKV wait wizard-1 'Install mode' 30`. The menu offers `Simple — quick setup, smart defaults` and `Advanced — full control over all settings`.
- **Choose simple mode.** Run `$LKV pick wizard-1 Simple` then `$LKV wait wizard-1 'Which agent do you want to deploy|Rename this AWS account' 180`.
- **Account rename, if asked.** If the line printed is `Rename this AWS account?`, the cursor is on `Rename to <name>` and Enter would rename the account. Run `$LKV pick wizard-1 Skip` then `$LKV wait wizard-1 'Which agent do you want to deploy' 180`. An account already named `Lowkey...` is not asked and prints `✓ Account already named for Lowkey`.
- **Pack menu.** Above the menu, step `[1/6] Pre-flight checks` shows `✓ Identity:`, `Account:`, `Region:`, `Branch:` and a Bedrock line. Run `$LKV snap wizard-1 preflight-and-packs`.
- **Choose a pack.** Run `$LKV pick wizard-1 claude-code` then `$LKV wait wizard-1 'Permission profile' 60`. The screen shows `✓ Agent: claude-code`.
- **Choose a profile.** Run `$LKV pick wizard-1 personal_assistant` then `$LKV wait wizard-1 'Ready to deploy\?|quota increase' 180`. If the line printed asks about a VPC quota increase, the account's VPC quota is full or nearly full: answer no with `$LKV keys wizard-1 n` (it is a yes/no prompt; a yes files a quota request for the account), report it, and stop the recipe if the wizard then says the deploy will likely fail.
- **Review.** The review box shows `Agent  claude-code`, `Profile  personal_assistant`, an `Instance` row with a monthly price, and `Environment  claude-code-<n>-<hex>`. Run `$LKV snap wizard-1 review`.
- **Cancel.** Run `$LKV keys wizard-1 C-c` then `$LKV wait-exit wizard-1 15`. It prints `exited 130`, and `$LKV screen wizard-1 4` shows `✗ Cancelled`. Run `$LKV snap wizard-1 cancelled`.
- **Proof of no side effects.** Run `ENV=$($LKV env wizard-1)`, then `aws cloudformation describe-stacks --stack-name "$ENV-stack"` (must fail with `does not exist`) and `aws ec2 describe-vpcs --filters "Name=tag:loki:watermark,Values=$ENV" --query 'length(Vpcs)' --output text` (must print `0`). Save both outputs in the evidence folder.
- **Stop.** Run `$LKV stop wizard-1`. `~/.lowkey/verify/wizard-1/install.log` lists every AWS call the wizard made: all are `describe`, `get` or `list`, plus two Bedrock `converse` calls.
- **Quit path.** Run `$LKV start wizard-2`, `$LKV wait wizard-2 'Ready\?' 60`, `$LKV pick wizard-2 Quit`, `$LKV wait-exit wizard-2 15`. It prints `exited 0` and the screen shows `No resources created. Re-run when ready.`

## Gotchas

- Do not pick `Deploy` in this recipe. It starts a real, billed deployment at once: simple mode has no second question.
- The pre-flight step takes 10 to 40 seconds and calls Bedrock once. In an account without model access it prints a warning and goes on. The review box then has a `Bedrock ⚠` row.
- In advanced mode the first pre-flight question is `Deploy to account <id> in <region>?`, and later steps ask about instance size, VPC and security services.
- The account rename and VPC quota questions come up in simple mode too. A yes to either changes the account before the review screen. Never press a bare Enter on a menu you did not expect: read it with `$LKV screen` first.
- Some packs ask more before the review. `kiro-cli` asks about an API key, `kirocrew` about its code harness and Telegram, `troika` about its primary agent. `claude-code` asks nothing more, which is why this recipe uses it.
- An account with other Lowkey deployments prints `Found <n> existing Lowkey deployment(s)` before the review. That is a notice, not an error.
- The environment name is picked fresh on every run, so `$LKV env` is the only reliable way to know it.
- After Ctrl-C the installer's log ends with `installer exiting with code 130`, and a copy is saved to `~/.lowkey/logs/install-<date>-<pid>.log` like for every run.
- Leave the review menu with `C-c` only. Never send `Escape` or a bare Enter there: the menu's first option, and its fallback, is `Deploy`.
- The pack menu shows long lines. The harness terminal is 250 columns wide so they do not wrap. If you attach with a narrow terminal, the menu text wraps and `lkv pick` can fail.
