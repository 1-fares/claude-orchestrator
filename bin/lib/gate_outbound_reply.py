# gate_outbound_reply.py: the python checks of bin/hooks/gate-outbound-reply.sh. Run only through hook_py
# (bin/lib/hook-py.sh) as `gate_outbound_reply.py <subcommand>`: a subcommand allows only when HOOK_PY_ALLOW is
# printed last, and the hook refuses the send on any other outcome (a crash, a timeout, input it cannot read, a
# missing or cut-short file). Before, each check was a `python3 -c '...' 2>/dev/null` body, and a failure gave empty
# fields: the parse ended the hook with exit 0, an empty recipient list skipped the allow-list, and an empty
# credential verdict passed.
#   parse        the hook input -> six lines: tool name, state key, gate values, passwords, the text (tags stripped,
#                whitespace collapsed, so it holds no newline), "end of fields"
#   targets      the hook input -> every chat id, channel id and mail address, one per line; a recipient that is
#                not a readable address is refused, never dropped, and so is a word beside one
#   credentials  env GATES, PWS, LOGINS, MAX_AGE -> the gate values and passwords without a fresh measurement
import io
import json
import os
import re
import sys


def refuse(msg):
    print(msg, file=sys.stderr, flush=True)
    sys.exit(2)


def hook_input():
    d = json.load(sys.stdin)
    if not isinstance(d, dict):
        raise ValueError("the hook input is not a JSON object")
    t = d.get("tool_input", {}) or {}
    if not isinstance(t, dict):
        raise ValueError("tool_input is not a JSON object")
    return d, t


def sub_parse():
    import html
    d, t = hook_input()
    name = d.get("tool_name", "")
    if not isinstance(name, str) or re.search(r"[\x00-\x1f]", name):
        refuse("BLOCKED (outbound gate): tool_name is not a one-line string (%r); refused (fail closed)." % (name,))
    body = t.get("body_html") or t.get("body") or t.get("text") or t.get("message") or t.get("comment") or ""
    # strip tags, unescape entities, collapse whitespace
    txt = re.sub(r"<[^>]+>", " ", body)
    txt = html.unescape(txt)
    txt = re.sub(r"\s+", " ", txt).strip()
    key = t.get("chat_id") or t.get("channel_id") or t.get("to") or t.get("message_id") or ""
    key = re.sub(r"[^A-Za-z0-9]", "_", str(key))[:80]
    strip = lambda v: re.sub(r"[.,;:)\]]+$", "", v)   # prose punctuation after a value
    url_re = os.environ.get("GATE_URL_RE", ""); login_re = os.environ.get("GATE_LOGIN_RE", "")
    gates = [strip(v) for v in re.findall(url_re, txt)] if url_re else []
    pws = [strip(v) for v in re.findall(login_re, txt)] if login_re else []
    for line in (name, key, " ".join(gates), " ".join(pws), txt, "end of fields"):
        print(line)


def strings(v, key="to"):
    """Every (key, text) in a recipient value that is a dict or a list."""
    if isinstance(v, (dict, list)):
        for k, x in v.items() if isinstance(v, dict) else ((key, x) for x in v):
            yield from strings(x, k)
    else:
        yield key, str(v)


def leftover(text, one):
    """The first word of a recipient text that is neither an address nor a display name or a comment beside one, or "".
    A comma or semicolon ends a recipient, except in quotes; one=True: the text is one recipient (a list entry), so the
    display name may hold a comma (`Last, First <address>`)."""
    named = r"[^<>]*<[^<>]*@[^<>]*>\s*"
    if one and re.fullmatch(named, text):
        return ""
    for part in re.findall(r'(?:"[^"]*"|[^",;]|")+', text):
        part = re.sub(r"\([^()]*\)", " ", part)
        if not re.fullmatch(named, part):
            for w in part.split():
                if "@" not in w or w.startswith("@"):
                    return w
    return ""


def sub_targets():
    _, t = hook_input()
    out = []
    for k in ("chat_id", "channel_id"):
        v = t.get(k)
        if v: out.append(str(v))

    def unreadable(what):
        refuse("RULE 10 (gate): the recipient %r is not an address the gate can read, so it cannot be checked against "
               "the recipient allow-list; refused (fail closed). Write each recipient as name@domain." % (what,))
    # Every recipient entry must give at least one address, and every word holding "@" must be local@domain with one
    # "@": anything else is refused, never dropped (an entry the old pattern did not match skipped the allow-list). A
    # dict or list is read as its whole JSON text, so an address under any key is still checked. "@" or "@name" alone
    # is a display name.
    for k in ("to", "cc", "bcc", "recipients"):
        v = t.get(k)
        # A word beside an address that is none is a recipient nobody checked (`a@example.com, bob`). In a dict it counts
        # only in a text with an address in it or under an address key, not in a name or a type.
        for key, text in strings(v if v is not None else []):
            if "@" in text or re.search(r"(?i)address|mail|^(to|b?cc|recipients)$", key):
                w = "" if "name" in key.lower() else leftover(text, not isinstance(v, str))
                if w: unreadable(w)
        if isinstance(v, (str, dict)): v = [v]
        if v is not None and not isinstance(v, list): unreadable(v)
        for a in (v or []):
            if isinstance(a, (dict, list)): a = json.dumps(a, ensure_ascii=False)
            a = str(a).strip()
            found = []
            for w in re.split(r"[;,\s]+", a):
                w = w.strip("<>\"'(){}[]:")
                if "@" not in w or re.fullmatch(r"@[A-Za-z0-9_-]*", w): continue
                if w.count("@") != 1: unreadable(w)
                # The address itself: after a "<" glued to a display name, before ">" or "(", without "mailto:".
                w = re.split(r"[>(]", w.split("<")[-1])[0]
                local, _, dom = re.sub(r"(?i)^(mailto|smtp):", "", w).partition("@")
                local = local.replace('"', "")
                dom = dom.rstrip(".")
                if not local or not dom or ":" in local: unreadable(w)   # ":" in local: a source route "@a:x@b"
                found.append((local + "@" + dom).lower())
            if a and not found: unreadable(a)
            out.extend(found)
    print("\n".join(out))


def sub_credentials():
    import calendar
    import time
    gates = os.environ["GATES"].split(); pws = os.environ["PWS"].split()
    try:
        with open(os.environ["LOGINS"]) as fh:
            d = json.load(fh)
    except Exception:
        d = {}
    if not isinstance(d, dict):
        d = {}
    now = time.time(); ok_g = set(); ok_p = set()
    for env, rec in d.items():
        try:
            # verified_at is UTC ("...Z"): timegm, not mktime (the host may run in another time zone)
            ts = calendar.timegm(time.strptime(rec.get("verified_at", ""), "%Y-%m-%dT%H:%M:%SZ"))
        except Exception:
            continue
        if now - ts <= float(os.environ["MAX_AGE"]):
            ok_g.add(rec.get("gate", "")); ok_p.add(rec.get("password", ""))
    bad = [g for g in gates if g not in ok_g] + [p for p in pws if p not in ok_p]
    print(" ".join(bad))


SUBCOMMANDS = {"parse": sub_parse, "targets": sub_targets, "credentials": sub_credentials}


def refuse_unreadable(e):
    # Input a check cannot read (not JSON, not an object, a body that is not text, a lone surrogate) is refused with
    # one readable line, not a traceback. The line number is the last frame in this file, so a defect stays findable.
    import traceback
    here = [f.lineno for f in traceback.extract_tb(e.__traceback__) if f.filename == __file__]
    msg = ("%s: %s" % (type(e).__name__, e)).encode("ascii", "backslashreplace").decode("ascii")[:200]
    refuse("BLOCKED (outbound gate): check %s could not read this tool input (%s, at line %s); refused (fail closed)."
           % (sys.argv[1], msg, here[-1] if here else "?"))


if len(sys.argv) != 2 or sys.argv[1] not in SUBCOMMANDS:
    print("gate_outbound_reply.py: unknown subcommand %r" % (sys.argv[1:],), file=sys.stderr)
    sys.exit(1)
# stdout is held until the subcommand ends, then written with the allow marker in one write: a crash or a refusal
# leaves no partial output, and a value that cannot be printed (a lone surrogate) is a refusal, not an empty field.
_out, _buf = sys.stdout, io.StringIO()
sys.stdout = _buf
try:
    SUBCOMMANDS[sys.argv[1]]()
except Exception as _e:
    sys.stdout = _out
    refuse_unreadable(_e)
sys.stdout = _out
try:
    _out.write(_buf.getvalue() + "HOOK_PY_ALLOW\n")
    _out.flush()
except Exception as _e:
    refuse_unreadable(_e)
# end of gate_outbound_reply.py
