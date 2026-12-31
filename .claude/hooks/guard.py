#!/usr/bin/env python3
"""PreToolUse hook: sends release and test commands through the scripts that make them safe.

Blocks only what is actually being run, at the start of a command. A file, a commit
message or a search that merely mentions one of these is let through. The scripts call
the tools themselves, and hooks do not see inside a script.
"""

import json
import re
import shlex
import sys

QA = "Use scripts/qa.sh (fast [Test ...] or full). It runs hidden, silent and with its own settings."
SHIP = "Releases go through scripts/ship.sh, or scripts/unship.sh to withdraw one. They test and check first."
OPEN = "This would put Projector on the user's screen. Use scripts/qa.sh, or ask the user first."

WRAPPERS = {"sudo", "env", "command", "exec", "nohup", "time", "nice", "caffeinate", "xcrun", "arch", "then", "do", "else", "!", "(", "{"}


def simple_commands(text):
    """Yield the words of each command in a shell line, quotes respected."""
    text = re.sub(r"<<-?\s*(['\"]?)(\w+)\1.*?\n\s*\2\b", " ", text, flags=re.S)  # here-documents
    text = text.replace("\\\n", " ").replace("$(", " ; ").replace("`", " ; ").replace("\n", " ; ")
    lexer = shlex.shlex(text, posix=True, punctuation_chars=";&|()")
    lexer.whitespace_split = True
    lexer.commenters = ""
    words = []
    try:
        for token in lexer:
            if token and set(token) <= set(";&|()"):
                yield words
                words = []
            else:
                words.append(token)
    except ValueError:
        pass  # Unbalanced quotes: judge what was read.
    yield words


def program(words):
    """Drop assignments and wrappers in front of the program; return it with its arguments."""
    while words and (re.match(r"^\w+=", words[0]) or words[0].rsplit("/", 1)[-1] in WRAPPERS):
        words = words[1:]
        while words and re.match(r"-|\d+$", words[0]):
            words = words[1:]
    return (words[0].rsplit("/", 1)[-1], words[1:]) if words else ("", [])


def objection(text, depth=0):
    """The reason to refuse a command line, or None."""
    for words in simple_commands(text):
        name, args = program(words)
        if name == "taskpolicy":
            found = next((i for i, a in enumerate(args) if a.endswith("xcodebuild")), None)
            name, args = ("xcodebuild", args[found + 1:]) if found is not None else (name, args)
        if name in ("bash", "sh", "zsh", "eval") and depth < 3:
            flag = next((i for i, a in enumerate(args) if re.match(r"-[a-z]*c[a-z]*$", a)), None)
            for inner in [" ".join(args)] if name == "eval" else [] if flag is None else args[flag + 1:][:1]:
                if reason := objection(inner, depth + 1):
                    return reason
        if name == "gh" and args[:1] and args[0] in ("-R", "--repo"):
            args = args[2:]
        if name == "gh" and args[:1] and args[0].startswith("--repo="):
            args = args[1:]
        if name == "gh" and args[:1] == ["release"] and args[1:2] and args[1] in {"create", "new", "upload", "edit", "delete", "delete-asset"}:
            return SHIP
        if name == "xcodebuild" and {"test", "test-without-building"} & set(args):
            return QA
        if name == "open" and any(re.search(r"^Projector$|(^|/)Projector\.app/?$|\.projector/?$|^com\.projector\.(app|qa)$", a) for a in args):
            return OPEN
        if name in ("Projector", "ProjectorQA") and "--self-check" not in args:
            return OPEN
    return None


def main():
    try:
        command = json.load(sys.stdin).get("tool_input", {}).get("command", "")
    except ValueError:
        return 0
    if reason := objection(command):
        print(reason, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
