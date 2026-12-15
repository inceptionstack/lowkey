#!/usr/bin/env python3
"""Point Codex CLI at Amazon Bedrock by merging a managed block into config.toml.

Usage: bedrock-config.py <config.toml> <model-id> [--owner NAME] [--region REGION]
       bedrock-config.py <config.toml> --remove [--owner NAME]

Shared by the packs that run Codex on Bedrock (troika, kirocrew). Codex's
built-in `amazon-bedrock` provider signs requests with the AWS SDK credential
chain, so on EC2 the instance role is enough: no key is written anywhere.

Merge rules (never replace the whole file):
  1. Drop this owner's previous block (idempotent re-run).
  2. Drop `model = "..."` from the codex-cli pack's own managed block, so the
     file never holds two top-level `model` keys (a TOML error).
     approval_policy and sandbox_mode in that block are kept.
  3. Put the new block at the TOP, so its bare keys stay top-level and are not
     swallowed by a user's [table].

--remove drops this owner's block and nothing else (Codex goes back to its
own provider). The model argument is not used then.

--region writes the provider's region into the file. A process that does not
read the login shell's environment (a systemd service) needs it there.
"""
import argparse
import os
import re
import sys

CC_START = "# >>> managed by lowkey codex-cli pack >>>"
CC_END = "# <<< managed by lowkey codex-cli pack <<<"


def toml_escape(s):
    """Escape a value for a TOML basic string."""
    out = []
    for ch in s:
        code = ord(ch)
        if ch == "\\":
            out.append("\\\\")
        elif ch == '"':
            out.append('\\"')
        elif ch == "\t":
            out.append("\\t")
        elif ch == "\b":
            out.append("\\b")
        elif ch == "\f":
            out.append("\\f")
        elif code < 0x20 or code == 0x7F:
            out.append(f"\\u{code:04X}")
        else:
            out.append(ch)
    return "".join(out)


def strip_model_from_cc_block(text):
    cc_re = re.compile(re.escape(CC_START) + r"(.*?)" + re.escape(CC_END), re.DOTALL)

    def _replace(m):
        # Remove model = "..." lines (handles escaped quotes in the value)
        content = re.sub(r'\nmodel\s*=\s*"(?:[^"\\]|\\.)*"[ \t]*', "", m.group(1))
        return CC_START + content + CC_END

    return cc_re.sub(_replace, text, count=1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("path")
    ap.add_argument("model", nargs="?", default="")
    ap.add_argument("--remove", action="store_true")
    ap.add_argument("--owner", default="troika")
    ap.add_argument("--region", default="")
    args = ap.parse_args()
    if not args.remove and not args.model:
        ap.error("model is required unless --remove is given")

    for name, value in (("model", args.model), ("region", args.region), ("owner", args.owner)):
        # Newlines are illegal in TOML basic strings and would break the block.
        if "\n" in value or "\r" in value:
            sys.stderr.write(f"error: {name} contains newline: {value!r}\n")
            return 2

    start = f"# >>> managed by lowkey {args.owner} pack (bedrock) >>>"
    end = f"# <<< managed by lowkey {args.owner} pack (bedrock) <<<"
    block = (
        start + "\n"
        f"# Bedrock provider — managed by packs/{args.owner}/install.sh.\n"
        "# Edits inside this block will be overwritten on pack re-run.\n"
        'model_provider = "amazon-bedrock"\n'
        f'model = "{toml_escape(args.model)}"\n'
    )
    if args.region:
        block += f'model_providers.amazon-bedrock.aws.region = "{toml_escape(args.region)}"\n'
    block += end + "\n"

    existing = ""
    if os.path.exists(args.path):
        with open(args.path) as f:
            existing = f.read()

    # A block never runs past another START line, and takes the blank lines
    # after it, so repeated runs do not add blank lines.
    own_re = re.compile(
        re.escape(start) + r"(?:(?!" + re.escape(start) + r").)*?" + re.escape(end) + r"\n*",
        re.DOTALL,
    )
    # Codex rewrites config.toml when it re-adds a [table] and drops the
    # comment line above it. When that line was our END marker the old block
    # has no end: drop its own lines, or the file holds two `model_provider`
    # keys (a TOML error) after the next run.
    orphan_re = re.compile(
        re.escape(start) + r"\n"
        r"(?:# Bedrock provider[^\n]*\n|# Edits inside this block[^\n]*\n"
        r"|model_provider\s*=[^\n]*\n|model\s*=[^\n]*\n"
        r"|model_providers\.amazon-bedrock\.[^\n]*\n)*\n*"
    )

    def drop_own(text):
        return orphan_re.sub("", own_re.sub("", text))

    if args.remove:
        if start in existing:
            with open(args.path, "w") as f:
                f.write(drop_own(existing).lstrip("\n"))
            print(f"[ok] Bedrock config removed: {args.path}")
        return 0
    text = strip_model_from_cc_block(drop_own(existing))

    stripped = text.lstrip("\n")
    new = (block + "\n" + stripped) if stripped else block
    if not new.endswith("\n"):
        new += "\n"

    with open(args.path, "w") as f:
        f.write(new)
    print(f"[ok] Bedrock config merged: {args.path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
