# BOOTSTRAP-SKILLS.md — Skills Library Setup (Optional / Recovery)

> **Applies to:** All agents (with agent-specific sections below)

> **You probably don't need to run this.** As of PR #64, the `openclaw`
> pack pre-installs the loki-skills library automatically during EC2
> bootstrap and writes `memory/.bootstrapped-skills` for you. This doc
> is kept as a **manual recovery path** for when:
>
> - the auto-install was skipped (e.g. `git` missing, clone failure,
>   origin mismatch, empty corrupt repo) — see `packs/openclaw/install.sh`
> - you want to re-clone or move to a fork via `LOKI_SKILLS_REPO_URL`
>
> On another pack, re-run that pack's `packs/<pack>/install.sh` with the
> options you installed it with instead (on troika, the one of the agent that
> lacks its skills): the steps below clone into OpenClaw's folder.
>
> **Run this only if `memory/.bootstrapped-skills` is absent.** If it
> exists, skills are already set up — skip.

## 1. Install Skills

Clone the FastStart skills library into your workspace:

```bash
cd ~/.openclaw/workspace
git clone https://github.com/inceptionstack/loki-skills.git skills
```

This gives you specialized skills for:

| Category | Skills |
|----------|--------|
| **AWS Core** | aws-mcp, aws-infrastructure-as-code, cloud-architect, aws-agentcore |
| **Observability** | aws-observability, cloudwatch-application-signals, datadog, dynatrace |
| **Migration** | aws-graviton-migration, arm-soc-migration |
| **AI/ML** | strands, claude-agent-sdk, spark-troubleshooting-agent |
| **Serverless** | aws-amplify, lambda-durable, aws-healthomics |
| **Infrastructure** | terraform, saas-builder, cfn-stacksets |
| **Payments** | stripe, checkout |
| **DevOps** | figma, postman, neon, outline, reposwarm |
| **Testing** | cross-agent-test |

OpenClaw auto-discovers skills from the `skills/` directory — they're available immediately after cloning.

## 2. Verify

List the installed skills to confirm they're loaded:

```bash
ls -1 ~/.openclaw/workspace/skills/
```

Review what you have and tell the operator what capabilities are now available.

## 3. Keeping Skills Updated

To update skills later:

```bash
cd ~/.openclaw/workspace/skills && git pull
```

Consider adding this to a weekly cron to stay current.

## 4. Finish

After completing all steps:
```bash
mkdir -p memory && echo "Skills bootstrapped $(date -u +%Y-%m-%dT%H:%M:%SZ)" > memory/.bootstrapped-skills
```

Report the full list of installed skills to the operator.

---

## OpenClaw-Specific Configuration

OpenClaw auto-discovers skills from the `skills/` directory in the workspace. After cloning, skills are available immediately — no additional configuration needed.

## Hermes-Specific Configuration

Hermes has its own skills system at `~/.hermes/skills/` with auto-discovery, the `skill_manage` tool, and Skills Hub support. It also supports **external skill directories** — point it at the shared FastStart skills library:

```yaml
# In ~/.hermes/config.yaml
skills:
  external_dirs:
    - ~/.openclaw/workspace/skills
```

This makes all FastStart skills available alongside Hermes's built-in and agent-created skills. Local skills at `~/.hermes/skills/` take precedence if names conflict.

Skills appear as slash commands (e.g. `/aws-mcp`), in `skills_list()`, and in natural conversation. Hermes loads them progressively to minimize token usage.

To install additional skills from the Hermes Skills Hub:

```bash
hermes skills browse
hermes skills install <skill-name>
```
