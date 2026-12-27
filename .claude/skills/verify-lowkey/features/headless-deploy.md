# Headless deploy

A user who passes `-y` with a pack and a profile gets a deployment with no questions: pre-flight checks, the review box, a CloudFormation stack with live progress lines, a wait for the instance to bootstrap, and a completion screen with the command that opens a session on the instance. This creates billed AWS resources.

## Sub-features

- `deploy-preselect` prints `✓ Pack pre-selected: <pack>` and `✓ Profile pre-selected: <profile>`.
- `deploy-review` prints the review box without asking.
- `deploy-stack` prints step `[4/6] Deploy`, one line per stack resource, and `Stack deployment complete`.
- `deploy-bootstrap` prints step `[5/6] Bootstrap` and `✓ Lowkey is ready!`.
- `deploy-done` prints step `[6/6] Done!` with `Instance`, the `aws ssm start-session` command, and the pack's commands. Exit code 0.
- `deploy-agent` is the agent on the instance: its CLI runs as `ec2-user`.

## How to get to it (user POV)

- Run `curl -sfL install.lowkey.run | bash -s -- -y --pack <pack> --profile <profile>`.
- Run the wizard and choose `Deploy` on the review screen. The steps after the review are the same.

## Driving it with lkv

Preconditions:

- Baseline of `README.md`.
- Test deploys are allowed in this AWS account, and you will remove what you create.
- `$LKV doctor` shows `origin/<branch> matches HEAD` and no modified tracked files. Otherwise the instance bootstraps code that is not the code you mean to prove.

- **Start.** Run `$LKV start deploy-1 -- -y --pack claude-code --profile personal_assistant`. `personal_assistant` gives the instance no AWS rights beyond Bedrock and turns no security service on, so it is the cheapest safe choice. Use another pack or profile only when your change is about it.
- **Review.** Run `$LKV wait deploy-1 'Review & confirm' 240`, then `$LKV snap deploy-1 review` and `ENV=$($LKV env deploy-1)`. Write `$ENV` down: it names everything this run creates.
- **Stack.** Run `$LKV wait deploy-1 'Stack deployment complete' 900`. Lines such as `✓ Instance AWS::EC2::Instance CREATE_COMPLETE` appear as resources finish.
- **Done.** Run `$LKV wait-exit deploy-1 1500`. It prints `exited 0`. Run `$LKV snap deploy-1 done`. The whole run took 6 minutes for `claude-code` on 2026-12-19; a KiroCrew builder deploy takes longer.
- **Proof in AWS.** Run `aws cloudformation describe-stacks --stack-name "$ENV-stack" --query 'Stacks[0].[StackStatus,Outputs]'`. Status is `CREATE_COMPLETE`, and the outputs name `InstanceId`, `PackName` and `ProfileName`.
- **Proof on the instance.** Run `aws ssm send-command --instance-ids <InstanceId> --document-name AWS-RunShellScript --parameters "commands=[\"sudo -iu ec2-user bash -lc 'claude --version; ls /tmp/pack-*-done'\"]"`, then `aws ssm get-command-invocation --command-id <id> --instance-id <InstanceId>`. Standard output has the agent's version and `/tmp/pack-claude-code-done`. For another pack use its own CLI and marker.
- **Save.** Write the outputs of the two proofs to `~/.lowkey/verify/deploy-1/side-effects.txt`, then `$LKV stop deploy-1`.
- **Remove the test deployment.** By exact name, never by pattern:
  - `aws cloudformation delete-stack --stack-name "$ENV-stack"` then `aws cloudformation wait stack-delete-complete --stack-name "$ENV-stack"`.
  - Empty and delete the template bucket `$ENV-cfn-templates-<account-id>` (it holds object versions: delete those too).
  - Delete the SSM document `Lowkey-Session-<pack>` only when your run printed `✓ Created Lowkey-Session-<pack> SSM document` and no other instance tagged `loki:pack=<pack>` exists.
  - A KiroCrew deploy with dashboard sign-in also has, all in `us-east-1`: the stack `$ENV-edge-stack`, the versioned bucket `$ENV-edge-<account-id>` (empty it, versions included, then delete it), and secrets under `/lowkey/$ENV/`.
- **Confirm removal.** `aws cloudformation describe-stacks --stack-name "$ENV-stack"` fails with `does not exist`.

## Gotchas

- `-y` never asks. The first billed resources exist within a minute of start. To stop a run you did not mean, `$LKV keys <run> C-c` at once, then check for `$ENV-stack` and the bucket anyway.
- With `-y`, `builder` and `account_assistant` turn on Security Hub, GuardDuty, Inspector, Access Analyzer and AWS Config for the whole account, and they stay on after removal. Pass `--security-services off` unless your change is about them.
- `--debug-in-repo` clones the local repo's committed `HEAD` for the template and packs, but the instance fetches the branch from GitHub. An unpushed branch fails at bootstrap; uncommitted template edits are not deployed at all.
- Do not use `uninstall.sh` to remove a test deployment. Its default answer removes every Lowkey deployment in the account, and a shared test account has live ones.
- A failed stack rolls back but stays in `ROLLBACK_COMPLETE`, and the bucket stays. Remove both the same way.
- When the machine's setup fails, the installer prints up to 10 lines that name a failure above `✗ CloudFormation deployment failed`, under `Setup failed on the machine`. They come from the history of `/loki/setup-log`, only from versions this deploy's own machine wrote, with known secrets and links removed. No such lines means that there was no log of this deploy, that it named no failure, or that it could not be read.
- The completion screen of a KiroCrew deploy prints the dashboard admin password. It is then in `transcript.txt` and the snap.
- The bootstrap wait first deletes, then reads, the SSM parameters `/loki/setup-status` and `/loki/setup-step`. They are shared by the whole account and region. Two deploys there at the same time can read each other's status, so do not start a test deploy while someone else's deploy is bootstrapping.
- The deploy ends by writing the SSM document `Lowkey-Session-<pack>`. If it exists, the deploy updates it and makes the new version the default, for every live deployment of that pack in the region. With a branch that changes the pack's `shell-profile.sh`, that changes how other people's sessions start. Deploy a pack nobody else in the account runs, or say in your report that the document was updated.
- `$LKV env` gives the name on the latest review screen. Check it against the `Environment` row of your `review` snap before you delete anything.
