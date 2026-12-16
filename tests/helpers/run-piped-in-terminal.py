#!/usr/bin/env python3
"""Run `cat <script> | bash` inside a new terminal and type the given answers.

Usage: run-piped-in-terminal.py <script> <answers>
Prints what the terminal showed and exits with the script's exit code.
"""
import os
import pty
import sys

script, answers = sys.argv[1], sys.argv[2]
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "-c", 'cat "$1" | bash', "piped", script])
os.write(fd, answers.encode())
out = b""
while True:
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    out += chunk
sys.stdout.write(out.decode(errors="replace"))
status = os.waitpid(pid, 0)[1]
sys.exit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 1)
