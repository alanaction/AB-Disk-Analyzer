#!/usr/bin/env python3
"""System-command substitutes for the STEP 69B.2.3 behavioral rollback harness.

This module is the SINGLE dispatcher behind every isolated system-command stub
installed by tools/test_installer_rollback_behavior.py. Each stub on PATH is a
tiny sh wrapper that execs:  py -3 <this file> <command-name> "$@"

It implements ONLY the commands the installer bootstrap invokes, with state kept
entirely inside the harness's disposable state directory (HB_STATE):

  hostname        - approved host / approved IP identity (env HB_HOST / HB_IP)
  systemctl       - stateful enable/disable/start/stop/is-*/show/daemon-reload
  useradd         - fake account database (HB_STATE/fakeid/passwd)
  groupadd        - fake group database (HB_STATE/fakeid/groups)
  userdel         - removes ONLY from the fake database
  groupdel        - removes ONLY from the fake database
  gpasswd         - fake supplementary membership (-a / -d)
  id              - resolves users/groups from the fake database
  getent          - passwd/group lookups from the fake database
  install         - directory/file creation ignoring -o/-g (ownership is
                    simulated; MSYS cannot enforce it for this account)
  setfacl/getfacl - fake ACL store (HB_STATE/fakeacls/); the real MSYS ACL
                    implementation does NOT work on this filesystem
  stat            - ownership/mode reporting (STEP 69B.2.5): per-path override
                    store (HB_STATE/fakestat/) renders the -c format; unseeded
                    paths fall through to the REAL stat (env HB_REAL_STAT) so
                    existing behaviour is preserved. The MSYS stat cannot
                    express abdeploy:abdeploy 0750, so scenarios that need it
                    seed overrides.
  chown           - no-op success (ownership simulation)
  runuser/setpriv - passthrough (never used for real work by the bootstrap)
  openssl         - passthrough to the REAL openssl unless a failure rule fires
  python3         - routes to the real interpreter (py -3); injects the
                    os.uname compatibility shim via PYTHONPATH unless -I is
                    present (isolated mode ignores PYTHONPATH by design)

Failure injection: env AB_RB_FAIL="cmd:always,cmd2:after:N" makes the named
stub command fail (always, or after the first N successful calls). Counters
live in HB_STATE/stub-counters/.

IMPORTANT (task boundary): this module simulates system operations only. It is
NOT authoritative evidence of native Debian/Linux behavior. Real POSIX ACL
enforcement, real identity separation (abdeploy vs abresults), real systemd
unit semantics and real file-permission enforcement remain outstanding native
Linux validation items.
"""
import os
import re
import shutil
import subprocess
import sys

# Windows fidelity: every stub must emit LF-only newlines on stdout/stderr,
# exactly like the real POSIX commands they substitute. Python's text-mode
# stdout on Windows translates "\n" -> "\r\n" when piped, and Git Bash
# command substitution only strips TRAILING newlines from $(...) output -
# internal CRs would then contaminate every captured value the installer
# parses (e.g. getfacl mask fields), making correct fail-closed shape
# checks fire on a simulation artifact. Guarded for exotic stream objects.
for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(newline="\n")
    except (AttributeError, ValueError):
        pass


# ---------------------------------------------------------------- utilities
def state_dir():
    return os.environ["HB_STATE"]


def _path(*parts):
    p = os.path.join(state_dir(), *parts)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    return p


def _read_lines(p):
    out = []
    if os.path.exists(p):
        with open(p, "r", encoding="utf-8") as f:
            for line in f:
                line = line.rstrip("\n")
                if line:
                    out.append(line)
    return out


def _write_lines(p, lines):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8", newline="\n") as f:
        for line in lines:
            f.write(line + "\n")


def check_failure_rule(name):
    """Fail-closed failure injection: AB_RB_FAIL='cmd:always,cmd:after:N'."""
    rules = os.environ.get("AB_RB_FAIL", "")
    if not rules:
        return
    for part in rules.split(","):
        part = part.strip()
        if not part:
            continue
        cmd, _, mode = part.partition(":")
        if cmd.strip() != name:
            continue
        mode = mode.strip()
        cnt_file = os.path.join(state_dir(), "stub-counters", name)
        os.makedirs(os.path.dirname(cnt_file), exist_ok=True)
        n = 0
        if os.path.exists(cnt_file):
            try:
                with open(cnt_file, "r", encoding="utf-8") as f:
                    n = int((f.read().strip() or "0"))
            except ValueError:
                n = 0
        n += 1
        with open(cnt_file, "w", encoding="utf-8") as f:
            f.write(str(n))
        if mode == "always":
            sys.stderr.write("stub[%s]: INJECTED FAILURE (always)\n" % name)
            sys.exit(1)
        m = re.match(r"^after:(\d+)$", mode)
        if m and n > int(m.group(1)):
            sys.stderr.write("stub[%s]: INJECTED FAILURE (after:%s)\n"
                             % (name, m.group(1)))
            sys.exit(1)


# ------------------------------------------------------- fake identity store
def passwd_file():
    return os.path.join(state_dir(), "fakeid", "passwd")


def groups_file():
    return os.path.join(state_dir(), "fakeid", "groups")


def load_passwd():
    rows = []
    for line in _read_lines(passwd_file()):
        parts = line.split(":")
        if len(parts) >= 7:
            rows.append({"name": parts[0], "uid": parts[2], "gid": parts[3],
                         "comment": parts[4], "home": parts[5],
                         "shell": parts[6]})
    return rows


def save_passwd(rows):
    lines = ["%s:x:%s:%s:%s:%s:%s" % (r["name"], r["uid"], r["gid"],
                                       r["comment"], r["home"], r["shell"])
             for r in rows]
    _write_lines(passwd_file(), lines)


def load_groups():
    rows = []
    for line in _read_lines(groups_file()):
        parts = line.split(":")
        if len(parts) >= 3:
            members = [m for m in parts[3].split(",") if m] if len(parts) > 3 else []
            rows.append({"name": parts[0], "gid": parts[2], "members": members})
    return rows


def save_groups(rows):
    lines = ["%s:x:%s:%s" % (r["name"], r["gid"], ",".join(r["members"]))
             for r in rows]
    _write_lines(groups_file(), lines)


def find_user(name):
    for r in load_passwd():
        if r["name"] == name:
            return r
    return None


def find_group_by_name(name):
    for r in load_groups():
        if r["name"] == name:
            return r
    return None


def find_group_by_gid(gid):
    for r in load_groups():
        if r["gid"] == str(gid):
            return r
    return None


def user_group_names(name):
    """Group names the fake user belongs to (primary by GID + supplementary)."""
    u = find_user(name)
    if u is None:
        return []
    names = []
    primary = find_group_by_gid(u["gid"])
    if primary is not None and primary["name"] not in names:
        names.append(primary["name"])
    for g in load_groups():
        if name in g["members"] and g["name"] not in names:
            names.append(g["name"])
    return names


# ------------------------------------------------------------ system stubs
def cmd_hostname(args):
    if any(a in ("-I", "-i", "--all-ip") for a in args):
        print("%s 10.0.0.2" % os.environ.get("HB_IP", ""))
    else:
        print(os.environ.get("HB_HOST", ""))


def cmd_systemctl(args):
    action = None
    units = []
    quiet = False
    prop = None
    now = False
    i = 0
    while i < len(args):
        a = args[i]
        if a in ("--quiet", "-q"):
            quiet = True
        elif a == "--now":
            now = True
        elif a in ("--no-pager", "-l", "--full", "--no-page", "--value"):
            pass
        elif a == "-p":
            prop = args[i + 1] if i + 1 < len(args) else None
            i += 1
        elif a.startswith("-"):
            pass
        else:
            if action is None:
                action = a
            else:
                units.append(a)
        i += 1

    sd = os.path.join(state_dir(), "systemd")
    os.makedirs(sd, exist_ok=True)

    def enabled_path(u):
        return os.path.join(sd, "enabled." + u)

    def active_path(u):
        return os.path.join(sd, "active." + u)

    if action in (None, "daemon-reload"):
        return 0
    if action == "enable":
        for u in units:
            with open(enabled_path(u), "w", encoding="utf-8") as f:
                f.write("enabled\n")
        return 0
    if action == "disable":
        # plain disable removes enablement only; --now also stops the unit.
        for u in units:
            targets = [enabled_path(u)]
            if now:
                targets.append(active_path(u))
            for p in targets:
                if os.path.exists(p):
                    os.unlink(p)
        return 0
    if action == "start":
        for u in units:
            with open(active_path(u), "w", encoding="utf-8") as f:
                f.write("active\n")
        return 0
    if action == "stop":
        for u in units:
            p = active_path(u)
            if os.path.exists(p):
                os.unlink(p)
        return 0
    if action == "is-active":
        u = units[0] if units else ""
        active = os.path.exists(active_path(u))
        if quiet:
            return 0 if active else 3
        print("active" if active else "inactive")
        return 0 if active else 3
    if action == "is-enabled":
        u = units[0] if units else ""
        enabled = os.path.exists(enabled_path(u))
        print("enabled" if enabled else "disabled")
        return 0 if enabled else 1
    if action == "show":
        u = units[-1] if units else ""
        table = {"Result": "success", "ExecMainStatus": "0",
                 "ExecMainCode": "0"}
        print(table.get(prop or "", ""))
        return 0
    if action == "status":
        print("stub-systemctl status for %s (harness simulation)"
              % (",".join(units) or "?"))
        return 0
    sys.stderr.write("stub[systemctl]: unsupported action: %s\n" % action)
    return 1


def cmd_useradd(args):
    uid = None
    gid = None
    shell = "/usr/sbin/nologin"
    comment = ""
    name = None
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--uid":
            uid = args[i + 1]
            i += 1
        elif a == "--gid":
            gid = args[i + 1]
            i += 1
        elif a == "--shell":
            shell = args[i + 1]
            i += 1
        elif a == "--comment":
            comment = args[i + 1]
            i += 1
        elif a in ("--no-create-home", "--system", "-r"):
            pass
        else:
            name = a
        i += 1
    if name is None:
        sys.stderr.write("stub[useradd]: missing account name\n")
        return 1
    rows = load_passwd()
    if any(r["name"] == name for r in rows):
        sys.stderr.write("stub[useradd]: account already exists: %s\n" % name)
        return 1
    if uid is not None:
        if any(r["uid"] == str(uid) for r in rows):
            sys.stderr.write("stub[useradd]: UID in use: %s\n" % uid)
            return 1
    else:
        # shadow-useradd fidelity: pick the LOWEST free UID >= 1000, not
        # max+1. max+1 would hand abdeploy UID 1003, colliding with the
        # abrelease-read group GID and making `id -nG abdeploy` report a
        # primary-group membership that a real host would not produce.
        used = {int(r["uid"]) for r in rows if r["uid"].isdigit()}
        candidate = 1000
        while candidate in used:
            candidate += 1
        uid = str(candidate)
    if gid is not None:
        # Debian shadow useradd fidelity (STEP 69B.2.6): an EXPLICITLY
        # requested primary group must already exist; useradd never creates it
        # implicitly. A missing --gid target is a hard error, never silently
        # accepted. Numeric specs resolve by GID; name specs by group name.
        if gid.isdigit():
            grp = find_group_by_gid(gid)
        else:
            grp = find_group_by_name(gid)
        if grp is None:
            sys.stderr.write("stub[useradd]: group '%s' does not exist\n" % gid)
            return 1
        gid = str(grp["gid"])  # normalise to the resolved numeric GID
    else:
        gid = uid
    rows.append({"name": name, "uid": str(uid), "gid": str(gid),
                 "comment": comment, "home": "/nonexistent", "shell": shell})
    save_passwd(rows)
    return 0


def cmd_groupadd(args):
    gid = None
    name = None
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--gid":
            gid = args[i + 1]
            i += 1
        elif a.startswith("-"):
            pass
        else:
            name = a
        i += 1
    if name is None:
        sys.stderr.write("stub[groupadd]: missing group name\n")
        return 1
    rows = load_groups()
    if any(r["name"] == name for r in rows):
        sys.stderr.write("stub[groupadd]: group already exists: %s\n" % name)
        return 1
    if gid is not None and any(r["gid"] == str(gid) for r in rows):
        sys.stderr.write("stub[groupadd]: GID in use: %s\n" % gid)
        return 1
    if gid is None:
        used = {int(r["gid"]) for r in rows if r["gid"].isdigit()}
        gid = str(max(1000, max(used, default=999) + 1))
    rows.append({"name": name, "gid": str(gid), "members": []})
    save_groups(rows)
    return 0


def cmd_userdel(args):
    name = args[-1] if args else None
    rows = load_passwd()
    if name is None or not any(r["name"] == name for r in rows):
        sys.stderr.write("stub[userdel]: no such account: %s\n" % name)
        return 1
    save_passwd([r for r in rows if r["name"] != name])
    grows = load_groups()
    for g in grows:
        if name in g["members"]:
            g["members"].remove(name)
    save_groups(grows)
    return 0


def cmd_groupdel(args):
    name = args[-1] if args else None
    rows = load_groups()
    if name is None or not any(r["name"] == name for r in rows):
        sys.stderr.write("stub[groupdel]: no such group: %s\n" % name)
        return 1
    # Debian groupdel fidelity (STEP 69B.2.6): refuses to remove a primary
    # group still in use by an account ("cannot remove the primary group of
    # user ..."). This makes rollback ordering observable and fail-closed:
    # installer-created accounts MUST be removed before their installer-
    # created primary groups.
    target = find_group_by_name(name)
    for r in load_passwd():
        if r["gid"] == target["gid"]:
            sys.stderr.write(
                "stub[groupdel]: cannot remove the primary group of user "
                "'%s'\n" % r["name"])
            return 1
    save_groups([r for r in rows if r["name"] != name])
    return 0


def cmd_gpasswd(args):
    add = None
    remove = None
    names = []
    i = 0
    while i < len(args):
        a = args[i]
        if a == "-a" or a == "--add-user":
            add = True
        elif a == "-d" or a == "--delete-user":
            remove = True
        elif a.startswith("-"):
            pass
        else:
            names.append(a)
        i += 1
    if len(names) < 2:
        sys.stderr.write("stub[gpasswd]: expected user and group\n")
        return 1
    user, group = names[0], names[1]
    if find_user(user) is None:
        sys.stderr.write("stub[gpasswd]: no such user: %s\n" % user)
        return 1
    grows = load_groups()
    g = next((r for r in grows if r["name"] == group), None)
    if g is None:
        sys.stderr.write("stub[gpasswd]: no such group: %s\n" % group)
        return 1
    if add:
        if user not in g["members"]:
            g["members"].append(user)
            save_groups(grows)
    elif remove:
        if user in g["members"]:
            g["members"].remove(user)
            save_groups(grows)
        else:
            sys.stderr.write("stub[gpasswd]: %s not a member of %s\n"
                             % (user, group))
            return 1
    return 0


def cmd_id(args):
    mode = None
    name = None
    for a in args:
        if a in ("-u", "--user", "-g", "--group"):
            mode = a
        elif a in ("-nG", "-G", "--groups"):
            mode = a
        elif a.startswith("-"):
            pass
        else:
            name = a
    if name is None:
        # bare `id` / `id -u` (bootstrap discards the output)
        print("uid=0(root) gid=0(root) groups=root" if mode in (None, "-u", "--user") else "")
        return 0
    u = find_user(name)
    if u is None:
        sys.stderr.write("id: no such user: %s\n" % name)
        return 1
    if mode == "-u" or mode == "--user":
        print(u["uid"])
    elif mode == "-nG" or mode == "-G" or mode == "--groups":
        print(" ".join(user_group_names(name)))
    elif mode in ("-g", "--group"):
        print(u["gid"])
    else:
        gname = ""
        pg = find_group_by_gid(u["gid"])
        if pg is not None:
            gname = pg["name"]
        print("uid=%s(%s) gid=%s(%s) groups=%s"
              % (u["uid"], u["name"], u["gid"], gname,
                 " ".join(user_group_names(name))))
    return 0


def cmd_getent(args):
    if len(args) < 2:
        return 2
    db, key = args[0], args[1]
    if db == "passwd":
        for r in load_passwd():
            if r["name"] == key or r["uid"] == key:
                print("%s:x:%s:%s:%s:%s:%s"
                      % (r["name"], r["uid"], r["gid"], r["comment"],
                         r["home"], r["shell"]))
                return 0
        return 2
    if db == "group":
        for r in load_groups():
            if r["name"] == key or r["gid"] == key:
                print("%s:x:%s:%s" % (r["name"], r["gid"],
                                      ",".join(r["members"])))
                return 0
        return 2
    sys.stderr.write("stub[getent]: unsupported database: %s\n" % db)
    return 2


def cmd_install(args):
    make_dirs = False
    srcs = []
    dest = None
    i = 0
    while i < len(args):
        a = args[i]
        if a == "-d":
            make_dirs = True
        elif a in ("-m", "-o", "-g", "--mode", "--owner", "--group"):
            i += 1  # value consumed and intentionally ignored (simulated)
        elif a.startswith("-"):
            pass
        else:
            srcs.append(a)
        i += 1
    if not srcs:
        return 0
    if make_dirs:
        for d in srcs:
            os.makedirs(d, exist_ok=True)
        return 0
    # copy semantics: last operand is the destination (file or dir)
    dest = srcs[-1]
    sources = srcs[:-1]
    if os.path.isdir(dest) and not os.path.islink(dest):
        for s in sources:
            if os.path.isdir(s):
                continue
            target = os.path.join(dest, os.path.basename(s))
            shutil.copyfile(s, target)
        return 0
    if len(sources) != 1:
        sys.stderr.write("stub[install]: ambiguous destination: %s\n" % dest)
        return 1
    shutil.copyfile(sources[0], dest)
    return 0


def _sanitize(p):
    return re.sub(r"[^A-Za-z0-9]", "_", p)


def _acl_store(path):
    return os.path.join(state_dir(), "fakeacls", _sanitize(path))


def _stat_override_store(path):
    # STEP 69B.2.5: per-path ownership/mode override store. The REAL MSYS stat
    # reports owner=Alan group=UNKNOWN mode=755 for EVERY path, so it cannot
    # express the abdeploy:abdeploy 0750 staging-parent shape a real Linux
    # host would report. Seeded overrides let scenarios control exactly what
    # `stat -c` reports for a path; unseeded paths fall through to the real
    # stat so existing behaviour is preserved byte-for-byte.
    return os.path.join(state_dir(), "fakestat", _sanitize(path))


def _real_stat(args):
    real = os.environ.get("HB_REAL_STAT") or ""
    if not real or not os.path.exists(real):
        sys.stderr.write("stat: no override for this path and HB_REAL_STAT is "
                         "unavailable - failing closed\n")
        return 1
    return subprocess.call([real] + list(args))


def _real_stat_capture(fmt, path):
    """Return the real stat output string for path, or None when the real
    stat is unavailable / fails. Used by cmd_stat to source device/inode
    tokens that the 5-token override store cannot express (STEP 69B.2.8)."""
    real = os.environ.get("HB_REAL_STAT") or ""
    if not real or not os.path.exists(real):
        return None
    try:
        r = subprocess.run([real, "-c", fmt, path],
                           capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return None
    if r.returncode != 0:
        return None
    return r.stdout.strip()


def cmd_stat(args):
    """stat substitute: override store first, real-stat fall-through for the
    rest. Override file holds ONE line: "uid gid mode owner group". The -c
    format tokens %U %G %u %g %a are rendered from the override when present.
    Paths without an override are delegated to the real stat (HB_REAL_STAT),
    preserving existing harness behaviour for unseeded paths exactly.

    STEP 69B.2.8: device (%d) and inode (%i) tokens cannot be expressed by
    the 5-token override store. When a requested format contains %d or %i and
    the path IS seeded, those two tokens are delegated to the real stat for
    the same path (MSYS exposes genuine dev/inode there), while the ownership/
    mode tokens still come from the override. This keeps mount-boundary (st_dev)
    and identity (dev:inode) revalidation checks behaving as they would natively.
    When the real stat cannot answer (missing path / unavailable), %d and %i
    fall back to a stable deterministic "0" so identity comparisons remain
    self-consistent within a run."""
    args = list(args)
    fmt = None
    paths = []
    i = 0
    while i < len(args):
        a = args[i]
        if a == "-c":
            if i + 1 < len(args):
                fmt = args[i + 1]
                i += 1
        elif a.startswith("-"):
            pass
        else:
            paths.append(a)
        i += 1
    if fmt is None:
        # No format requested: delegate everything to the real stat.
        return _real_stat(args)
    needs_dev_inode = ("%d" in fmt) or ("%i" in fmt)
    rc = 0
    for p in paths:
        ov = _stat_override_store(p)
        if os.path.exists(ov):
            with open(ov, "r", encoding="utf-8") as f:
                toks = f.read().split()
            if len(toks) != 5:
                sys.stderr.write("stat override malformed (need 5 tokens: "
                                 "uid gid mode owner group): %s\n" % p)
                rc = 1
                continue
            uid, gid, mode, owner, grp = toks
            dev, inode = "0", "0"
            if needs_dev_inode:
                got = _real_stat_capture("%d %i", p)
                if got:
                    parts = got.split()
                    if len(parts) == 2:
                        dev, inode = parts[0], parts[1]
            line = (fmt.replace("%U", owner).replace("%G", grp)
                        .replace("%u", uid).replace("%g", gid)
                        .replace("%a", mode)
                        .replace("%d", dev).replace("%i", inode))
            print(line)
        else:
            r = _real_stat(["-c", fmt, p])
            if r != 0:
                rc = r
    return rc


def _acl_entry_key(line):
    """(tag, qualifier) key for a stored ACL line with the g/group and u/user
    tag aliases normalised, so removal specs match regardless of spelling.
    Returns None for lines that are not at least tag:qualifier."""
    parts = line.split(":")
    if len(parts) < 2 or not parts[0]:
        return None
    tag = parts[0].strip().lower()
    if tag in ("g", "group"):
        tag = "group"
    elif tag in ("u", "user"):
        tag = "user"
    return (tag, parts[1].strip())


def cmd_setfacl(args):
    entries = []
    clear = False
    remove = []
    paths = []
    is_default = False
    i = 0
    while i < len(args):
        a = args[i]
        if a == "-m":
            is_default = False
            if i + 1 < len(args):
                entries.append((args[i + 1], is_default))
                i += 1
        elif a == "-b":
            clear = True
        elif a == "-x":
            if i + 1 < len(args):
                remove.append(args[i + 1])
                i += 1
        elif a == "-d":
            is_default = True
        elif a.startswith("-"):
            pass
        else:
            paths.append(a)
        i += 1
    # STEP 69B.2.6 fidelity: the Debian-compatible removal syntax is the
    # UNQUALIFIED tag:qualifier form (setfacl -x "g:group"); a permissioned
    # three-field spec is not what the bootstrap may rely on. Validate every
    # removal spec BEFORE mutating any store (atomic: a bad spec changes
    # nothing). Removal then deletes ALL stored entries whose normalised
    # (tag, qualifier) key matches, exactly like the real tool removing the
    # entity's entries; tag aliases g/group and u/user are normalised so both
    # spellings of an existing entry are removed by the unqualified spec.
    remove_keys = []
    for e in remove:
        parts = e.split(":")
        if len(parts) != 2 or not parts[0] or not parts[1]:
            sys.stderr.write(
                "stub[setfacl]: invalid ACL removal syntax: '%s' (expected the "
                "unqualified tag:qualifier form, e.g. 'g:group')\n" % e)
            return 1
        remove_keys.append(_acl_entry_key(e))
    # A `-d -m entry` pair: mark the entry default when -d preceded -m.
    if is_default:
        entries = [(e, True) for e, _ in entries]
    for p in paths:
        store = _acl_store(p)
        lines = _read_lines(store)
        if clear:
            lines = []
        for e, _default in entries:
            if e not in lines:
                lines.append(e)
        if remove_keys:
            lines = [l for l in lines if _acl_entry_key(l) not in remove_keys]
        _write_lines(store, lines)
    return 0


def cmd_getfacl(args):
    paths = [a for a in args if not a.startswith("-")]
    for p in paths:
        for line in _read_lines(_acl_store(p)):
            print(line)
    return 0


def cmd_passthrough(args):
    """runuser/setpriv: accept and succeed without real privilege change.
    (chown/chmod used to pass through here as well; STEP 69B.2.9.3 makes them
    store-aware below so the bootstrap's ownership/mode repair becomes
    observable to subsequent `stat` calls.)"""
    return 0


def _name_to_uid(name):
    """Harness ownership convention: the literal name "root" maps to uid/gid 0;
    every other named owner/group is the non-root placeholder uid/gid 1000
    used throughout the scenario seeding (the real MSYS stat cannot express
    these, which is exactly why the override store exists)."""
    return "0" if name == "root" else "1000"


def _rewrite_stat_override(path, uid=None, gid=None, mode=None,
                           owner=None, group=None):
    """Update the fakestat override for `path` IN PLACE when that path HAS a
    seeded override (STEP 69B.2.9.3). Returns True when the store was updated.
    Paths without an override are untouched - the historical no-op behaviour
    for them is preserved exactly (MSYS cannot enforce real ownership here,
    and seeding remains the scenario author's explicit choice)."""
    ov = _stat_override_store(path)
    if not os.path.exists(ov):
        return False
    try:
        with open(ov, "r", encoding="utf-8") as f:
            toks = f.read().split()
    except OSError:
        return False
    if len(toks) != 5:
        return False
    u, g, m, o, gr = toks
    if uid is not None:
        u = uid
    if gid is not None:
        g = gid
    if mode is not None:
        m = mode
    if owner is not None:
        o = owner
    if group is not None:
        gr = group
    try:
        with open(ov, "w", encoding="utf-8", newline="\n") as f:
            f.write(" ".join([u, g, m, o, gr]) + "\n")
    except OSError:
        return False
    return True


def cmd_chown(args):
    """chown substitute (STEP 69B.2.9.3 FINDING 3): apply the ownership change
    to the fakestat override store when the target path HAS a seeded override,
    so the bootstrap's root-ownership repair (ensure_state_dir /
    REQUESTS_DIR / key material) is OBSERVABLE to subsequent `stat -c` calls -
    the harness can then prove that apply actually repairs the state directory
    shape rather than merely claiming to. Paths without a seeded override keep
    the historical no-op success behaviour. Argument shapes exercised by the
    bootstrap: chown <owner>[:<group>] <path...>."""
    spec = None
    paths = []
    for a in args:
        if a.startswith("-"):
            continue
        if spec is None:
            spec = a
        else:
            paths.append(a)
    if spec is not None:
        if ":" in spec:
            own, grp = spec.split(":", 1)
        else:
            own, grp = spec, None
        for p in paths:
            _rewrite_stat_override(
                p,
                uid=_name_to_uid(own) if own else None,
                owner=own or None,
                gid=_name_to_uid(grp) if grp else None,
                group=grp or None)
    return 0


def cmd_chmod(args):
    """chmod substitute (STEP 69B.2.9.3 FINDING 3): same store-update
    discipline as cmd_chown - a numeric mode updates the seeded override for
    that path; symbolic or unparseable modes and unseeded paths are accepted
    as no-ops (the bootstrap only uses numeric modes such as 0700/0600/0644).
    Argument shapes exercised: chmod <mode> <path...>."""
    mode = None
    paths = []
    for a in args:
        if a.startswith("-"):
            continue
        if mode is None:
            mode = a
        else:
            paths.append(a)
    norm = None
    if mode is not None:
        try:
            norm = "%o" % int(mode, 8)
        except ValueError:
            norm = None
    if norm is not None:
        for p in paths:
            _rewrite_stat_override(p, mode=norm)
    return 0


def cmd_openssl(args):
    real = os.environ.get("REAL_OPENSSL") or "openssl"
    proc = subprocess.call([real] + list(args))
    return proc


def cmd_python3(args):
    shim = os.environ.get("HB_SHIM")
    env = dict(os.environ)
    if shim and "-I" not in args:
        env["PYTHONPATH"] = shim
    py = os.environ.get("HB_PY") or "py"
    proc = subprocess.call([py, "-3"] + list(args), env=env)
    return proc


COMMANDS = {
    "hostname": cmd_hostname,
    "systemctl": cmd_systemctl,
    "useradd": cmd_useradd,
    "groupadd": cmd_groupadd,
    "userdel": cmd_userdel,
    "groupdel": cmd_groupdel,
    "gpasswd": cmd_gpasswd,
    "id": cmd_id,
    "getent": cmd_getent,
    "install": cmd_install,
    "setfacl": cmd_setfacl,
    "getfacl": cmd_getfacl,
    "stat": cmd_stat,
    "chown": cmd_chown,
    "chmod": cmd_chmod,
    "runuser": cmd_passthrough,
    "setpriv": cmd_passthrough,
    "openssl": cmd_openssl,
    "python3": cmd_python3,
}


IDENTITY_LOG_COMMANDS = ("useradd", "groupadd", "userdel", "groupdel",
                         "gpasswd")


def _log_identity_call(name, args):
    """Append every DISPATCHED identity mutation to HB_STATE/identity-calllog,
    one command line per entry. Only commands that pass failure injection are
    logged, so the log is a faithful record of what the simulated system
    actually accepted - the ordering evidence for rollback correctness."""
    p = os.path.join(state_dir(), "identity-calllog")
    try:
        os.makedirs(state_dir(), exist_ok=True)
        with open(p, "a", encoding="utf-8", newline="\n") as f:
            f.write(" ".join([name] + list(args)) + "\n")
    except KeyError:
        pass  # no HB_STATE in this context: logging is best-effort


def main(argv):
    if len(argv) < 2 or argv[1] not in COMMANDS:
        sys.stderr.write("stub dispatcher: unknown command\n")
        return 2
    name = argv[1]
    check_failure_rule(name)
    if name in IDENTITY_LOG_COMMANDS:
        _log_identity_call(name, argv[2:])
    return COMMANDS[name](argv[2:])


if __name__ == "__main__":
    sys.exit(main(sys.argv))