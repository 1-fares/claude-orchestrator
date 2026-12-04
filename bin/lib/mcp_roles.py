#!/usr/bin/env python3
"""mcp_roles.py: the MCP servers each role loads (bin/lib/role-launch.sh).

mcp-roles.conf maps a role to server names, one role per line: `<role> [<server> ...]`; `#` starts a comment; a role
alone on its line loads no server; a role not listed keeps the default set. The definitions are taken from
~/.claude.json at launch, never from the repository, because they can hold credentials (http headers, tokens).

  mcp_roles.py servers --role R --conf F         print the role's servers; exit 3 when the role is not listed
  mcp_roles.py write --role R --out FILE --conf F [--claude-json J] [--project DIR]
        write {"mcpServers": {...}} for the role to FILE (mode 0600, its directory 0700, replaced atomically); a
        listed server that ~/.claude.json does not define is skipped with a line on stderr. Exit 0 written, 3 the role
        is not listed (nothing written: the caller keeps the default MCP set), 1 error.
  mcp_roles.py names --file FILE                  print the server names a written file holds
"""
import argparse
import json
import os
import re
import sys
import tempfile

RE_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")


def read_conf(path):
    roles = {}
    with open(path) as fh:
        for n, line in enumerate(fh, 1):
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            parts = line.split()
            bad = [p for p in parts if not RE_NAME.match(p)]
            if bad:
                print("mcp_roles: %s:%d: bad name %s, line ignored" % (path, n, bad[0]), file=sys.stderr)
                continue
            roles[parts[0]] = parts[1:]
    return roles


def servers_for(role, conf):
    """The role's server list, or None when the role is not listed or the file cannot be read (default set)."""
    try:
        roles = read_conf(conf)
    except OSError as e:
        if os.path.exists(conf):
            print("mcp_roles: cannot read %s: %s" % (conf, e), file=sys.stderr)
        return None
    return roles.get(role)


def definitions(claude_json, project):
    with open(claude_json) as fh:
        d = json.load(fh)
    out = {}
    if project:
        p = (d.get("projects") or {}).get(project) or {}
        out.update(p.get("mcpServers") or {})
    out.update(d.get("mcpServers") or {})   # user scope wins over a project entry of the same name
    return out


def write_atomic(path, obj):
    d = os.path.dirname(os.path.abspath(path))
    os.makedirs(d, mode=0o700, exist_ok=True)
    os.chmod(d, 0o700)
    fd, tmp = tempfile.mkstemp(prefix=".mcp-", dir=d)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w") as fh:
            json.dump(obj, fh, indent=1, sort_keys=True)
            fh.write("\n")
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("servers")
    s.add_argument("--role", required=True)
    s.add_argument("--conf", required=True)
    w = sub.add_parser("write")
    w.add_argument("--role", required=True)
    w.add_argument("--out", required=True)
    w.add_argument("--conf", required=True)
    w.add_argument("--claude-json", default=os.path.join(os.environ.get("CLAUDE_CONFIG_DIR") or
                                                         os.path.expanduser("~"), ".claude.json"))
    w.add_argument("--project")
    n = sub.add_parser("names")
    n.add_argument("--file", required=True)
    a = ap.parse_args()

    if a.cmd == "names":
        try:
            with open(a.file) as fh:
                print(" ".join(sorted((json.load(fh).get("mcpServers") or {}).keys())))
        except (OSError, ValueError) as e:
            print("mcp_roles: cannot read %s: %s" % (a.file, e), file=sys.stderr)
            return 1
        return 0
    want = servers_for(a.role, a.conf)
    if want is None:
        return 3
    if a.cmd == "servers":
        print(" ".join(want))
        return 0
    defs = {}
    if want:
        try:
            defs = definitions(a.claude_json, a.project)
        except (OSError, ValueError) as e:
            print("mcp_roles: cannot read %s: %s" % (a.claude_json, e), file=sys.stderr)
            return 1
    out = {}
    for name in want:
        if name in defs and isinstance(defs[name], dict):
            out[name] = defs[name]
        else:
            print("mcp_roles: %s: server %s is not defined in %s, skipped" % (a.role, name, a.claude_json),
                  file=sys.stderr)
    try:
        write_atomic(a.out, {"mcpServers": out})
    except OSError as e:
        print("mcp_roles: cannot write %s: %s" % (a.out, e), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
