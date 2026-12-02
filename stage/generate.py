#!/usr/bin/env python3
"""Generate stage/dat401-talk.el (the demo-it steps) from TALK.md.

    python3 stage/generate.py           # write stage/dat401-talk.el
    python3 stage/generate.py --check   # exit 1 if it's out of date

It reads TALK.md through speaker's parser (speaker --json), so both tools
agree on what a command is and where it runs. Each talk step becomes:

    a section + layout change, merged into its first action;
    one demo-it step per command (typed into its pane, or pasted: ```sh
    pane B paste), race row, AI prompt and code excerpt (each opened like a
    file), and stage direction.

Nothing on screen says it's a demo: no titles, and ★ key points aren't
shown (you say them). Typed lines lose their indentation, as a person
typing them would.

A stage direction is an HTML comment, hidden on GitHub, one F12 each:

    <!-- stage: highlight identifier -->   highlight the "identifier" value in
                                           the last command's output (any JSON
                                           field), or parts of an EXPLAIN plan:
                                           scan, sort, filter, cond, time, dpu
                                           (several at once: `highlight time dpu`)
    <!-- stage: clear -->                  clear the highlights (the next
                                           command does too, unless it pastes)
    <!-- stage: open pane B -->            put pane B on screen
    <!-- stage: close pane shell -->       take the shell off screen; no F12 of
                                           its own: it happens with the next one

Placeholders like <cluster-id> are pasted, not typed. While highlights are
on, a pasted value is highlighted too.

A code excerpt is a fence with a path after the language (```ts
demo/api/src/db.ts). Its lines must appear in that file verbatim and in
order; a `...` line (or `// ...`, `# ...`, `-- ...`) skips ahead. Generation
fails if an excerpt no longer matches its file.

Spoken text and expected output don't become steps: you say those.
"""
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
OUT = os.path.join(HERE, "dat401-talk.el")
REX_OUT = os.path.join(HERE, "rex", "talk.lua")

JOB_ID_LITERAL = re.compile(r"(wait_for_job\(')[a-z0-9]{26}('\))")


class ExcerptError(Exception):
    pass


ELISION = {"...", "…", "// ...", "# ...", "-- ...", "/* ... */"}


def excerpt_ranges(excerpt, source):
    """1-based (first, last) line ranges of SOURCE that EXCERPT shows. Lines
    between elisions must be consecutive in SOURCE; an elision searches ahead."""
    src = [l.rstrip() for l in source.splitlines()]
    chunks, cur = [], []
    for line in excerpt.splitlines():
        if line.strip() in ELISION:
            if cur:
                chunks.append(cur)
            cur = []
        else:
            cur.append(line.rstrip())
    if cur:
        chunks.append(cur)
    if not chunks:
        raise ExcerptError("the excerpt is empty")
    ranges, at = [], 0
    for chunk in chunks:
        n = len(chunk)
        for i in range(at, len(src) - n + 1):
            if src[i:i + n] == chunk:
                ranges.append((i + 1, i + n))
                at = i + n
                break
        else:
            raise ExcerptError("not found (in order) in the file: %r" % chunk[0])
    return ranges


def spans_text(spans):
    return "".join(s[0] for s in spans)


def strip_comment(line, marker):
    """Drop a trailing `marker` comment outside quotes (needs whitespace before it)."""
    quote = None
    i = 0
    while i < len(line):
        c = line[i]
        if quote:
            if c == quote:
                quote = None
        elif c in ("'", '"'):
            quote = c
        elif line.startswith(marker, i) and (i == 0 or line[i - 1] in " \t"):
            return line[:i].rstrip()
        i += 1
    return line.rstrip()


def lowercase_sql(text):
    """SQL as a person types it: lower case, except inside quotes ('Hello,
    DSQL', "Quoted", '{"category": "Rust"}') and <placeholders>."""
    out, quote, i = [], None, 0
    while i < len(text):
        c = text[i]
        if quote:
            out.append(c)
            if c == quote:
                quote = None
        elif c in ("'", '"'):
            quote = c
            out.append(c)
        elif c == "<":
            m = re.match(r"<[A-Za-z][A-Za-z0-9_-]*>", text[i:])
            if m:
                out.append(m.group(0))
                i += len(m.group(0))
                continue
            out.append(c)
        else:
            out.append(c.lower())
        i += 1
    return "".join(out)


def clean_command(text, lang):
    """What gets typed: no comment lines, no trailing comments, no indentation,
    real placeholders."""
    marker = "--" if lang in ("sql", "psql") else "#"
    out = []
    for line in text.splitlines():
        if line.strip().startswith(marker):
            continue
        line = strip_comment(line, marker).lstrip()
        line = JOB_ID_LITERAL.sub(r"\1<job_id>\2", line)
        if line.strip():
            out.append(lowercase_sql(line) if lang in ("sql", "psql") else line)
    return "\n".join(out)


REGION = r"[a-z]{2}-[a-z]+-\d"
REGIONS = ["us-west-2", "us-east-1"]   # the finished app's two Regions, left to right


def panes_for(target, command):
    """speaker's target label -> the panes to type into."""
    t = (target or "").lower()
    if "both panes" in t:
        return ["a", "b"]
    if "both regions" in t:
        return list(REGIONS)
    m = re.search(r"\bpane (%s)\b" % REGION, t)
    if m:
        return [m.group(1)]
    if "pane b" in t:
        return ["b"]
    if "pane a" in t:
        return ["a"]
    m = re.search(r"\bpane (shell|events)\b", t)
    if m:
        return [m.group(1)]
    if t.startswith("psql"):
        return ["a"]
    first = command.strip().splitlines()[0] if command.strip() else ""
    if first.startswith("./events/") or "events/target" in first:
        return ["events"]
    if "loadgen" in command:
        return ["load"]
    return ["shell"]


def statement_end(line, lang):
    """Does LINE finish a command? A shell line always does; in SQL, a ; or a
    backslash command (\\gset, \\d+, \\q)."""
    if lang not in ("sql", "psql"):
        return True
    l = line.strip()
    return l.endswith(";") or l.startswith("\\") or l.endswith("\\gset")


def statements(text, lang):
    """TEXT as its commands, one per F12: a multi-line SQL statement stays
    together, but two statements are two presses (the presenter's control)."""
    out, cur = [], []
    for line in text.splitlines():
        cur.append(line)
        if statement_end(line, lang):
            out.append("\n".join(cur))
            cur = []
    if cur:
        out.append("\n".join(cur))
    return out


def split_paste(text):
    """A pasted block that ends by starting psql: the paste, then psql as its own
    press (paste the settings, then connect)."""
    lines = text.splitlines()
    if len(lines) > 1 and lines[-1].strip() == "psql":
        return "\n".join(lines[:-1]), "psql"
    return text, None


def layout_for(panes):
    s = set(panes)
    if "load" in s:
        return ["load"]
    if s & set(REGIONS):
        return list(REGIONS)
    if "b" in s:
        return ["a", "b"]
    if "claude" in s:
        return ["a"]            # dat401-agent opens its own frame
    if "events" in s:
        return ["a", "events"]
    if "shell" in s:
        return ["a", "shell"]
    return ["a"]


def el(s):
    """An Emacs Lisp string literal."""
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def el_panes(panes):
    return "'" + panes[0] if len(panes) == 1 else "'(" + " ".join(panes) + ")"


PANES = ("a", "b", "shell", "events")


def cue_form(direction, pane, line):
    """A <!-- stage: ... --> direction -> an Elisp form."""
    words = direction.split()
    if len(words) >= 4 and words[0] == "send" and words[-2] == "to":
        # A key press in a pane's program: the load generator's f.
        return "(dat401-send-keys '%s %s)" % (words[-1].lower(), el(" ".join(words[1:-2])))
    if len(words) >= 2 and words[0] == "cue":
        # A reminder for the presenter (switch to the browser), shown when
        # the command before it is done. It rides along with that F12.
        return "(dat401-cue %s)" % el(" ".join(words[1:]))
    if len(words) >= 2 and words[0] == "highlight":
        return "(dat401-highlight '%s %s)" % (pane, " ".join(el(w) for w in words[1:]))
    if words == ["clear"]:
        return "(dat401-unhighlight)"
    if len(words) == 3 and words[0] in ("open", "close") and words[1] == "pane" \
            and words[2].lower() in PANES:
        return "(dat401-%s '%s)" % (words[0], words[2].lower())
    raise SystemExit("TALK.md line %s: unknown stage direction %r (expected `highlight "
                     "<field>`, `clear`, `cue <text>`, `send <keys> to <pane>`, or `open|close pane <pane>`)"
                     % (line, direction))


def step_forms(step):
    """(comment, form) pairs for one talk step's beats."""
    forms = []
    last_pane = "a"
    merge = []      # forms that ride along with the next F12 (close pane)

    def add(panes, comment, form):
        if merge:
            form = "(progn %s %s)" % (" ".join(merge), form)
            comment = "(%s) %s" % (", ".join("close" for _ in merge), comment)
            merge.clear()
        forms.append((panes, comment, form))

    for b in step["beats"]:
        kind = b["kind"]
        if kind in ("RUN", "RACE"):
            lang = (b["elems"][0].get("lang") or "sql") if b["elems"] and b["elems"][0].get("kind") == "code" else "sql"
            if kind == "RACE":
                lang = "sql"
            text = clean_command(b.get("command") or "", lang)
            if not text:
                continue
            panes = panes_for(b.get("target"), text)
            last_pane = panes[-1]
            recall = re.search(r"\brecall\b:?\s*(.*)$", b.get("target") or "")
            if recall:
                # Run again from psql's history: Ctrl-R and a few characters.
                search = lowercase_sql(recall.group(1).strip()) or text.splitlines()[-1].rstrip(";")[-12:]
                add(panes, "recall (Ctrl-R %s)" % search,
                    "(dat401-recall '%s %s %s)" % (panes[0], el(text), el(search)))
            elif len(panes) == 2:
                # Both panes (or both Regions): each statement typed in the
                # first, then (another F12) copied from its screen into the
                # second, as you would. Not typed twice.
                first, second = panes
                for stmt in statements(text, lang):
                    add([first], "%s %s (in %s)" % (kind.lower(), b.get("target") or "", first),
                        "(dat401-run '%s %s)" % (first, el(stmt)))
                    if stmt.lstrip().startswith("\\"):
                        # A psql command (\\timing): quicker to type than to copy.
                        add([second], "run in %s" % second, "(dat401-run '%s %s)" % (second, el(stmt)))
                    else:
                        add([second], "copy into %s" % second,
                            "(dat401-copy-into '%s '%s %s)" % (first, second, el(stmt)))
            elif "paste" in (b.get("target") or "").lower().split():
                block, then = split_paste(text)
                add(panes, "paste %s" % b.get("target"),
                    "(dat401-paste '%s %s)" % (panes[0], el(block)))
                if then:
                    add(panes, "run %s" % then, "(dat401-run '%s %s)" % (panes[0], el(then)))
            else:
                # One F12 per statement: the presenter decides when each runs.
                for stmt in statements(text, lang):
                    add(panes, "%s %s" % (kind.lower(), b.get("target") or ""),
                        "(dat401-run %s %s)" % (el_panes(panes), el(stmt)))
        elif kind == "PROMPT":
            # Claude Code full screen with the prompt already in it, never
            # submitted; the next F12 closes it ("I did this earlier, so you
            # don't have to wait").
            add(["claude"], "prompt, shown in the agent", "(dat401-agent %s)" % el(b.get("command") or ""))
            add([], "close the agent", "(dat401-quit-agent)")
        elif kind == "CUE":
            form = cue_form(b["target"], last_pane, b["line"])
            if form.startswith("(dat401-close "):
                merge.append(form)
            elif form.startswith("(dat401-cue ") and forms:
                panes, comment, prev = forms[-1]
                forms[-1] = (panes, "%s, then cue %s" % (comment, b["target"][4:]),
                             "(progn %s %s)" % (prev, form))
            else:
                add([], "stage: %s" % b["target"], form)
        elif kind == "SHOW":
            path = b["target"]
            try:
                with open(os.path.join(REPO, path)) as f:
                    ranges = excerpt_ranges(b["elems"][0]["text"], f.read())
            except (OSError, ExcerptError) as e:
                raise SystemExit("TALK.md line %s: excerpt of %s: %s" % (b["line"], path, e))
            add([], "code %s" % path, "(dat401-code %s '(%s))" % (
                el(path), " ".join("(%d . %d)" % r for r in ranges)))
    for form in merge:          # a close with nothing after it
        forms.append(([], "close", form))
    return forms


def talk_prompts(talk):
    """Every PROMPT in the talk's steps, in order."""
    return [b.get("command") or "" for part in talk["parts"] if part["talk"]
            for s in part["steps"] if s["talk"] for b in s["beats"] if b["kind"] == "PROMPT"]


def generate(talk):
    lines = [
        ";;; dat401-talk.el --- The DAT403 demo-it steps  -*- lexical-binding: t; -*-",
        ";;",
        ";; GENERATED by stage/generate.py from TALK.md. Don't edit: change TALK.md and",
        ";; run `python3 stage/generate.py`.",
        "",
        ";;; Code:",
        "",
        "(require 'dat401-stage)",
        "",
    ]
    steps = []      # (comment, form)
    index = []      # (title, 1-based step number)
    first = True
    for part in talk["parts"]:
        if not part["talk"]:
            continue
        for s in part["steps"]:
            if not s["talk"]:
                continue
            title = s["title"] if not s.get("label") else "%s · %s" % (s["label"], s["title"])
            forms = step_forms(s)
            if first:
                # demo-it runs its first step on start: just set the scene.
                steps.append(("start: %s" % title,
                              "(progn (dat401-section %s) (dat401-layout 'a))" % el(title)))
                index.append((title, len(steps)))
                first = False
            if not forms:
                continue
            # The layout the first command needs. Later commands add panes as
            # they need them (step 1: create the cluster in A, then connect
            # in A and B).
            p0, c0, f0 = forms[0]
            index.append((title, len(steps) + 1))
            if p0[:1] == ["shell"]:
                # The shell joins whatever's on screen (under psql A, the
                # two Regions, or the load generator).
                scene = "(dat401--show 'shell)"
            elif p0[:1] == ["claude"]:
                # The agent takes the whole screen, then puts back what was there.
                scene = ""
            else:
                layout = layout_for(p0[:1]) if p0 else ["a"]
                scene = "(dat401-layout %s)" % " ".join("'" + p for p in layout)
            head = "(progn (dat401-section %s) %s)" % (el(title), " ".join(x for x in (scene, f0) if x))
            steps.append(("%s (TALK.md line %s): %s" % (title, s["line"], c0), head))
            for _, c, f in forms[1:]:
                steps.append((c, f))
    lines.append("(setq dat401--steps-index")
    lines.append("      '(" + "\n        ".join("(%s . %d)" % (el(t), n) for t, n in index) + "))")
    lines.append("")
    # The agent panes are started, prompts and all, when the stage starts.
    lines.append(";; The prompts, in order: each gets its own Claude Code pane at `dat401-start'.")
    lines.append("(setq dat401--prompts")
    lines.append("      (list " + "\n            ".join(el(t) for t in talk_prompts(talk)) + "))")
    lines.append("")
    lines.append("(demo-it-create")
    lines.append(" :advanced-mode")
    for n, (comment, form) in enumerate(steps, 1):
        lines.append(" ;; %d. %s" % (n, comment.replace("\n", " ")))
        lines.append(" " + form)
    lines.append(" )")
    lines.append("")
    lines.append(";;; dat401-talk.el ends here")
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------------------
# The same talk for the Rex stage (stage/rex): each F12 is a list of ops that
# stage/rex/dat401.lua performs. The beats are read exactly as for Emacs, but
# highlights are left to the presenter (the mouse), so they're not presses.

def lua(s):
    """A Lua string literal. JSON's escapes are Lua's, apart from \\u, which
    ensure_ascii=False never needs for printable text."""
    out = json.dumps(s, ensure_ascii=False)
    if "\\u" in out:
        raise SystemExit("can't write %r as a Lua string" % s)
    return out


def lua_value(v):
    if isinstance(v, str):
        return lua(v)
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, (list, tuple)):
        return "{" + ", ".join(lua_value(x) for x in v) + "}"
    raise TypeError(v)


def lua_op(op):
    keys = ["op"] + sorted(k for k in op if k != "op")
    return "{" + ", ".join("%s = %s" % ("[\"from\"]" if k == "from" else k, lua_value(op[k])) for k in keys) + "}"


def describe_op(op):
    o = op["op"]
    if o in ("run",):
        return "%s in %s: %s" % (o, "+".join(op["panes"]), op["text"].splitlines()[0][:60])
    if o == "keys":
        return "keys %s: %s" % (op["pane"], op["text"])
    if o in ("paste", "recall"):
        return "%s in %s: %s" % (o, op["pane"], op["text"].splitlines()[0][:60])
    if o == "copy_into":
        return "copy %s -> %s" % (op["from"], op["to"])
    if o in ("layout",):
        return "layout %s" % " ".join(op["panes"])
    if o in ("show", "open", "close"):
        return "%s %s" % (o, op["pane"])
    if o == "section":
        return op["title"]
    if o == "cue":
        return "cue %s" % op["text"]
    return o


def rex_presses(step):
    """One talk step's F12 presses for Rex: each a list of ops."""
    presses = []
    merge = []      # ops that ride along with the next press (close pane)

    def add(ops):
        if merge:
            ops = merge + ops
            del merge[:]
        presses.append(ops)

    for b in step["beats"]:
        kind = b["kind"]
        if kind in ("RUN", "RACE"):
            lang = (b["elems"][0].get("lang") or "sql") if b["elems"] and b["elems"][0].get("kind") == "code" else "sql"
            if kind == "RACE":
                lang = "sql"
            text = clean_command(b.get("command") or "", lang)
            if not text:
                continue
            panes = panes_for(b.get("target"), text)
            recall = re.search(r"\brecall\b:?\s*(.*)$", b.get("target") or "")
            if recall:
                search = lowercase_sql(recall.group(1).strip()) or text.splitlines()[-1].rstrip(";")[-12:]
                add([{"op": "recall", "pane": panes[0], "text": text, "search": search}])
            elif len(panes) == 2:
                first, second = panes
                for stmt in statements(text, lang):
                    add([{"op": "run", "panes": [first], "text": stmt}])
                    if stmt.lstrip().startswith("\\"):
                        add([{"op": "run", "panes": [second], "text": stmt}])
                    else:
                        add([{"op": "copy_into", "from": first, "to": second, "text": stmt}])
            elif "paste" in (b.get("target") or "").lower().split():
                block, then = split_paste(text)
                add([{"op": "paste", "pane": panes[0], "text": block}])
                if then:
                    add([{"op": "run", "panes": [panes[0]], "text": then}])
            else:
                for stmt in statements(text, lang):
                    add([{"op": "run", "panes": panes, "text": stmt}])
        elif kind == "PROMPT":
            add([{"op": "agent", "text": b.get("command") or ""}])
            add([{"op": "quit_agent"}])
        elif kind == "CUE":
            words = b["target"].split()
            if (words and words[0] == "highlight") or words == ["clear"]:
                continue        # the presenter highlights with the mouse
            if len(words) >= 4 and words[0] == "send" and words[-2] == "to":
                add([{"op": "keys", "pane": words[-1].lower(), "text": " ".join(words[1:-2])}])
                continue
            if len(words) >= 2 and words[0] == "cue":
                cue = {"op": "cue", "text": " ".join(words[1:])}
                if presses:
                    presses[-1].append(cue)     # shown once the command before it is done
                else:
                    add([cue])                  # a press of its own
                continue
            if len(words) == 3 and words[0] in ("open", "close") and words[1] == "pane" \
                    and words[2].lower() in PANES:
                op = {"op": words[0], "pane": words[2].lower()}
                if words[0] == "close":
                    merge.append(op)
                else:
                    add([op])
                continue
            raise SystemExit("TALK.md line %s: unknown stage direction %r" % (b["line"], b["target"]))
        elif kind == "SHOW":
            path = b["target"]
            try:
                with open(os.path.join(REPO, path)) as f:
                    ranges = excerpt_ranges(b["elems"][0]["text"], f.read())
            except (OSError, ExcerptError) as e:
                raise SystemExit("TALK.md line %s: excerpt of %s: %s" % (b["line"], path, e))
            add([{"op": "code", "path": path, "ranges": [list(r) for r in ranges]}])
    for op in merge:            # a close with nothing after it
        presses.append([op])
    return presses


def first_pane(ops):
    for op in ops:
        if op["op"] == "close":
            continue
        if op["op"] == "agent":
            return "claude"
        if "panes" in op:
            return op["panes"][0]
        if "pane" in op:
            return op["pane"]
        if "from" in op:
            return op["from"]
        return None
    return None


def generate_rex(talk):
    presses = []    # lists of ops
    index = []      # (title, 1-based press number)
    first = True
    for part in talk["parts"]:
        if not part["talk"]:
            continue
        for s in part["steps"]:
            if not s["talk"]:
                continue
            title = s["title"] if not s.get("label") else "%s · %s" % (s["label"], s["title"])
            ps = rex_presses(s)
            if first:
                # The first press sets the scene, as demo-it's first step does.
                presses.append([{"op": "section", "title": title}, {"op": "layout", "panes": ["a"]}])
                index.append((title, len(presses)))
                first = False
            if not ps:
                continue
            index.append((title, len(presses) + 1))
            p = first_pane(ps[0])
            if p == "shell":
                scene = [{"op": "show", "pane": "shell"}]
            elif p == "claude":
                scene = []
            else:
                scene = [{"op": "layout", "panes": layout_for([p]) if p else ["a"]}]
            presses.append([{"op": "section", "title": title}] + scene + ps[0])
            presses.extend(ps[1:])
    lines = [
        "-- talk.lua: the DAT403 talk for the Rex stage. One entry per F12 press.",
        "--",
        "-- GENERATED by stage/generate.py from TALK.md. Don't edit: change TALK.md and",
        "-- run `python3 stage/generate.py`.",
        "",
        "return {",
        "  index = {",
    ]
    lines += ["    {%s, %d}," % (lua(t), n) for t, n in index]
    lines += ["  },", "  -- Each prompt gets its own Claude Code pane at cmd=start.", "  prompts = {"]
    lines += ["    %s," % lua(t) for t in talk_prompts(talk)]
    lines += ["  },", "  presses = {"]
    for n, ops in enumerate(presses, 1):
        lines.append("    -- %d. %s" % (n, "; ".join(describe_op(o) for o in ops).replace("\n", " ")))
        lines.append("    {" + ", ".join(lua_op(o) for o in ops) + "},")
    lines += ["  },", "}", ""]
    return "\n".join(lines)


def load_talk():
    out = subprocess.run([sys.executable, os.path.join(REPO, "speaker", "speaker"), "--json",
                          os.path.join(REPO, "TALK.md")],
                         check=True, capture_output=True, text=True).stdout
    return json.loads(out)


def main(argv):
    talk = load_talk()
    outputs = [(OUT, generate(talk), lambda t: "%d steps" % t.count("\n ;; ")),
               (REX_OUT, generate_rex(talk), lambda t: "%d presses" % t.count("\n    -- "))]
    if "--check" in argv:
        stale = []
        for path, text, _ in outputs:
            current = open(path).read() if os.path.exists(path) else ""
            if current != text:
                stale.append(os.path.relpath(path, REPO))
        if stale:
            print("%s out of date: run python3 stage/generate.py" % " and ".join(stale))
            return 1
        print("stage/dat401-talk.el and stage/rex/talk.lua are up to date")
        return 0
    for path, text, count in outputs:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)
        print("wrote %s (%s)" % (os.path.relpath(path, REPO), count(text)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
