"""The top level of Codex's config.toml: everything above the first [table].

Shared by the codex-cli pack's own merge (install.sh) and bedrock-config.py.
Not a full TOML parser: the Python on Amazon Linux 2023 has none.
"""
import re

# What decides where a statement ends: strings, comments, brackets, line ends.
_TOKEN = re.compile(
    r'"""(?:[^\\]|\\.)*?"{3,5}|\'\'\'.*?\'{3,5}|"(?:[^"\\\n]|\\.)*"|\'[^\'\n]*\'|#[^\n]*|[\[\]{}\n]',
    re.DOTALL,
)


def drop_top_level(text, keys, comments=()):
    """Return text without the top-level assignments to keys, and without the
    top-level comment lines that start with one of comments.

    A key inside a [table], or a line inside a multi-line string or array, is
    left alone.
    """
    key_re = re.compile(r"[ \t]*([\"']?)(?:" + "|".join(map(re.escape, keys)) + r")\1[ \t]*=")
    kept, pos = [], 0
    while pos < len(text) and not re.compile(r"[ \t]*\[").match(text, pos):
        depth, end = 0, len(text)
        for token in _TOKEN.finditer(text, pos):
            t = token.group(0)
            if t in ("[", "{"):
                depth += 1
            elif t in ("]", "}"):
                depth -= 1
            elif t == "\n" and depth <= 0:
                end = token.end()
                break
        else:
            # A bracket or quote that never closes: take one line, not the rest.
            if depth > 0 and "\n" in text[pos:]:
                end = text.index("\n", pos) + 1
        statement = text[pos:end]
        if not key_re.match(statement) and not statement.lstrip().startswith(tuple(comments)):
            kept.append(statement)
        pos = end
    return "".join(kept) + text[pos:]
