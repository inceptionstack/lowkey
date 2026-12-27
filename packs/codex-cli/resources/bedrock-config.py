#!/usr/bin/env python3
"""Point Codex CLI at Amazon Bedrock by merging a managed block into config.toml.

Usage: bedrock-config.py <config.toml> <model-id> [--owner NAME] [--region REGION]
       bedrock-config.py <config.toml> --remove [--owner NAME]
       bedrock-config.py <config.toml> --show-region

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
read the login shell's environment (a systemd service) needs it there. When
the file already sets that region outside the block, it is changed in place:
TOML allows the key only once.

--show-region prints the provider's region that is in the file, then "hand" or
"pack" for who set it, or nothing. In the pack's own block of an older file,
which does not record it, the region counts as the pack's.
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


PROVIDER = "model_providers.amazon-bedrock"
# The region this pack wrote, on a line of its own: a later run can tell a
# region that was changed by hand from its own.
WRITTEN = "# Region written by this pack: "


class UnsupportedShape(Exception):
    pass


def user_region(text, new=None):
    """Find the Bedrock provider's region in text: (region or None, text).

    With `new`, that region is replaced. When the file has a table that our
    top-level dotted key may not stand next to (a TOML error), the region is
    added in that table. None means: nothing there, the managed block can hold
    the key. A shape that cannot be changed safely raises UnsupportedShape.
    """
    lines = text.splitlines(keepends=True)
    # Tables the key can be added to, best first.
    names = {PROVIDER + ".aws": "region", PROVIDER: "aws.region", "model_providers": "amazon-bedrock.aws.region"}
    table, headers = "", {}
    for i, line in enumerate(lines):
        if re.match(r"\s*\[", line):
            m = re.match(r"""\s*\[((?:[^\[\]"'#]|"[^"]*"|'[^']*')+)\]\s*(?:#.*)?$""", line)
            table = re.sub(r"[\s\"']", "", m.group(1)) if m else "[["  # [[array]]: never ours
            if table in names:
                headers[table] = i
            continue
        m = re.match(r"\s*([\w.\"' -]+?)\s*=\s*(.*)", line)
        if not m:
            continue
        key = (table + "." if table else "") + re.sub(r"[\s\"']", "", m.group(1))
        if key == PROVIDER + ".aws.region":
            value = re.compile(r"(=\s*)([\"'])(.*?)\2")
        elif key in (PROVIDER + ".aws", PROVIDER):  # aws = { region = "..." }
            value = re.compile(r"(\bregion\s*=\s*)([\"'])(.*?)\2")
        elif key == "model_providers":
            raise UnsupportedShape(line.strip())
        else:
            continue
        found = value.search(line)
        if found and '"""' not in line and "\'\'\'" not in line:
            if new is not None:
                lines[i] = line[: found.start()] + found.group(1) + f'"{toml_escape(new)}"' + line[found.end():]
            return found.group(3), "".join(lines)
        if key != PROVIDER + ".aws" or not re.match(r"\{.*\}", m.group(2)):
            raise UnsupportedShape(line.strip())
        if new is not None:
            comma = "" if re.match(r"\{\s*\}", m.group(2)) else ","
            lines[i] = re.sub(r"\{\s*", lambda _: f'{{ region = "{toml_escape(new)}"{comma} ', line, count=1)
        return "", "".join(lines)
    for name, key in names.items():
        if name in headers:
            if new is not None:
                i = headers[name]
                lines[i] = lines[i].rstrip("\n") + f'\n{key} = "{toml_escape(new)}"\n'
            return "", "".join(lines)
    return None, text


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("path")
    ap.add_argument("model", nargs="?", default="")
    ap.add_argument("--remove", action="store_true")
    ap.add_argument("--show-region", action="store_true")
    ap.add_argument("--owner", default="troika")
    ap.add_argument("--region", default="")
    args = ap.parse_args()
    if not (args.remove or args.show_region or args.model):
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
        + (f"{WRITTEN}{args.region}\n" if args.region else "") +
        'model_provider = "amazon-bedrock"\n'
        f'model = "{toml_escape(args.model)}"\n'
    )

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
        r"(?:# Bedrock provider[^\n]*\n|# Edits inside this block[^\n]*\n|# Region written[^\n]*\n"
        r"|model_provider\s*=[^\n]*\n|model\s*=[^\n]*\n"
        r"|model_providers\.amazon-bedrock\.[^\n]*\n)*\n*"
    )

    def drop_own(text):
        return orphan_re.sub("", own_re.sub("", text))

    if args.show_region:
        rest = drop_own(existing)
        own = existing if start in existing else ""
        outside = user_region(rest)[0]
        region = outside or user_region(own)[0]
        recorded = re.search("^" + WRITTEN + r"(\S+)$", own, re.MULTILINE)
        by_hand = region != recorded.group(1) if recorded else bool(outside)
        if region:
            print(region, "hand" if by_hand else "pack")
        return 0
    if args.remove:
        if start in existing:
            with open(args.path, "w") as f:
                f.write(drop_own(existing).lstrip("\n"))
            print(f"[ok] Bedrock config removed: {args.path}")
        return 0
    text = strip_model_from_cc_block(drop_own(existing))
    if args.region:
        region, text = user_region(text, args.region)
        if region is None:
            block += f'{PROVIDER}.aws.region = "{toml_escape(args.region)}"\n'
    block += end + "\n"

    stripped = text.lstrip("\n")
    new = (block + "\n" + stripped) if stripped else block
    if not new.endswith("\n"):
        new += "\n"

    with open(args.path, "w") as f:
        f.write(new)
    print(f"[ok] Bedrock config merged: {args.path}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except UnsupportedShape as e:
        sys.exit(f"error: cannot set the Bedrock region in {sys.argv[1]}: write this line as a [model_providers.amazon-bedrock.aws] table first: {e}")
