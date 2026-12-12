#!/usr/bin/env python3
import os, re, sys, json, time, uuid, socket, hashlib, subprocess, tempfile, shutil, tarfile, datetime, urllib.parse
from http.server import HTTPServer, BaseHTTPRequestHandler
from socketserver import ThreadingMixIn

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
ARGS = sys.argv[1:]
DBMS_SH = os.path.join(SCRIPT_DIR, "dbms.sh")
DB_ROOT = os.path.join(SCRIPT_DIR, "databases")
BACKUP_DIR = os.path.join(SCRIPT_DIR, "backups")
UNDO_DIR = os.path.join(SCRIPT_DIR, ".undo_history")
USERS_DB = os.path.join(SCRIPT_DIR, ".users_auth.db")
LEGACY_AUTH = os.path.join(SCRIPT_DIR, ".auth")

os.makedirs(DB_ROOT, exist_ok=True)
os.makedirs(BACKUP_DIR, exist_ok=True)
os.makedirs(UNDO_DIR, exist_ok=True)

UNDO_STACK = []
REDO_STACK = []
MAX_UNDO_STEPS = 30

ANSI_RE = re.compile(r'\x1B(?:[@-Z\\-_]|\[[0-?]*[ -/]*[@-~])')

def strip_ansi(text: str) -> str:
    return ANSI_RE.sub('', text or '')

def append_wal(db_name: str, user: str, role: str, action: str):
    if not db_name:
        return
    dbp = os.path.join(DB_ROOT, db_name)
    if os.path.isdir(dbp):
        ts = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        with open(os.path.join(dbp, "audit.wal"), "a", encoding="utf-8") as wf:
            wf.write(f"[{ts}] USER={user} ROLE={role} {action}\n")

# ==================== UNIVERSAL UNDO / REDO ENGINE ====================
def _capture_snapshot_dir(target_dir: str, kind: str, db_name: str = "", extra: dict = None):
    os.makedirs(target_dir, exist_ok=True)
    meta = {"kind": kind, "db": db_name, "extra": extra or {}}
    if kind == "db" and db_name:
        src = os.path.join(DB_ROOT, db_name)
        dst = os.path.join(target_dir, "db_data")
        if os.path.isdir(src):
            shutil.copytree(src, dst, dirs_exist_ok=True)
            meta["existed"] = True
        else:
            meta["existed"] = False
    elif kind == "auth":
        for idx, p in enumerate((USERS_DB, LEGACY_AUTH)):
            if os.path.exists(p):
                shutil.copy2(p, os.path.join(target_dir, f"auth_{idx}"))
    elif kind == "all_dbs":
        dst = os.path.join(target_dir, "all_dbs")
        if os.path.isdir(DB_ROOT):
            shutil.copytree(DB_ROOT, dst, dirs_exist_ok=True)
    with open(os.path.join(target_dir, "snapshot.json"), "w", encoding="utf-8") as mf:
        json.dump(meta, mf)

def _restore_snapshot_dir(snap_dir: str):
    mf = os.path.join(snap_dir, "snapshot.json")
    if not os.path.exists(mf):
        return False
    meta = json.load(open(mf, "r", encoding="utf-8"))
    kind = meta.get("kind")
    db_name = meta.get("db") or ""
    extra = meta.get("extra") or {}

    if kind == "db" and db_name:
        target = os.path.join(DB_ROOT, db_name)
        src = os.path.join(snap_dir, "db_data")
        if meta.get("existed") and os.path.isdir(src):
            shutil.rmtree(target, ignore_errors=True)
            shutil.copytree(src, target, dirs_exist_ok=True)
        else:
            shutil.rmtree(target, ignore_errors=True)
        return True

    if kind == "db_rename":
        old_name = extra.get("old_name")
        new_name = extra.get("new_name")
        if old_name and new_name:
            p_new = os.path.join(DB_ROOT, new_name)
            p_old = os.path.join(DB_ROOT, old_name)
            if os.path.isdir(p_new) and not os.path.exists(p_old):
                os.rename(p_new, p_old)
                extra["old_name"], extra["new_name"] = new_name, old_name
                with open(mf, "w", encoding="utf-8") as f:
                    json.dump(meta, f)
                return True

    if kind == "auth":
        for idx, p in enumerate((USERS_DB, LEGACY_AUTH)):
            src = os.path.join(snap_dir, f"auth_{idx}")
            if os.path.exists(src):
                shutil.copy2(src, p)
            elif os.path.exists(p):
                os.remove(p)
        return True

    if kind == "all_dbs":
        src = os.path.join(snap_dir, "all_dbs")
        if os.path.isdir(src):
            shutil.rmtree(DB_ROOT, ignore_errors=True)
            shutil.copytree(src, DB_ROOT, dirs_exist_ok=True)
        return True

    return False

def push_undo_step(label: str, kind: str, db_name: str = "", extra: dict = None):
    global UNDO_STACK, REDO_STACK
    step_id = f"{int(time.time()*1000)}_{uuid.uuid4().hex[:6]}"
    sdir = os.path.join(UNDO_DIR, f"undo_{step_id}")
    _capture_snapshot_dir(sdir, kind, db_name, extra)
    UNDO_STACK.append({
        "id": step_id,
        "label": label,
        "kind": kind,
        "db": db_name,
        "extra": extra or {},
        "dir": sdir,
        "ts": datetime.datetime.now().strftime("%H:%M:%S")
    })
    for old in REDO_STACK:
        shutil.rmtree(old["dir"], ignore_errors=True)
    REDO_STACK.clear()
    while len(UNDO_STACK) > MAX_UNDO_STEPS:
        dropped = UNDO_STACK.pop(0)
        shutil.rmtree(dropped["dir"], ignore_errors=True)

def perform_undo(user="Ahmed", role="ADMIN"):
    if role == "GUEST":
        return {"ok": False, "error": "Permission denied: GUEST role is read-only."}
    if not UNDO_STACK:
        return {"ok": False, "error": "Nothing to undo."}
    step = UNDO_STACK.pop()
    redo_dir = os.path.join(UNDO_DIR, f"redo_{step['id']}")
    if step["kind"] == "db_rename":
        _capture_snapshot_dir(redo_dir, "db_rename", "", {
            "old_name": step["extra"].get("new_name"),
            "new_name": step["extra"].get("old_name")
        })
    else:
        _capture_snapshot_dir(redo_dir, step["kind"], step["db"], step["extra"])

    ok = _restore_snapshot_dir(step["dir"])
    shutil.rmtree(step["dir"], ignore_errors=True)
    if not ok:
        shutil.rmtree(redo_dir, ignore_errors=True)
        return {"ok": False, "error": "Failed to restore undo snapshot."}

    step["dir"] = redo_dir
    REDO_STACK.append(step)
    if step["db"]:
        append_wal(step["db"], user, role, f"UNDO: {step['label']}")
    return {"ok": True, "label": step["label"], "db": step["db"]}

def perform_redo(user="Ahmed", role="ADMIN"):
    if role == "GUEST":
        return {"ok": False, "error": "Permission denied: GUEST role is read-only."}
    if not REDO_STACK:
        return {"ok": False, "error": "Nothing to redo."}
    step = REDO_STACK.pop()
    undo_dir = os.path.join(UNDO_DIR, f"undo_{step['id']}")
    if step["kind"] == "db_rename":
        _capture_snapshot_dir(undo_dir, "db_rename", "", {
            "old_name": step["extra"].get("new_name"),
            "new_name": step["extra"].get("old_name")
        })
    else:
        _capture_snapshot_dir(undo_dir, step["kind"], step["db"], step["extra"])

    ok = _restore_snapshot_dir(step["dir"])
    shutil.rmtree(step["dir"], ignore_errors=True)
    if not ok:
        shutil.rmtree(undo_dir, ignore_errors=True)
        return {"ok": False, "error": "Failed to redo action."}

    step["dir"] = undo_dir
    UNDO_STACK.append(step)
    if step["db"]:
        append_wal(step["db"], user, role, f"REDO: {step['label']}")
    return {"ok": True, "label": step["label"], "db": step["db"]}

def undo_status():
    return {
        "can_undo": len(UNDO_STACK) > 0,
        "undo_count": len(UNDO_STACK),
        "last_undo": UNDO_STACK[-1]["label"] if UNDO_STACK else "",
        "can_redo": len(REDO_STACK) > 0,
        "redo_count": len(REDO_STACK),
        "last_redo": REDO_STACK[-1]["label"] if REDO_STACK else "",
    }

# ==================== AUTHENTICATION & RBAC ====================
def ensure_auth_seeded(force_defaults: bool = False):
    sa, sg = "iti47os", "iti47gu"
    ha = hashlib.sha256((sa + "ahmed").encode()).hexdigest()
    hg = hashlib.sha256((sg + "ahmed").encode()).hexdigest()

    existing = []
    has_ahmed = False
    has_guest = False
    if os.path.exists(USERS_DB):
        with open(USERS_DB, "r", encoding="utf-8", errors="ignore") as f:
            for l in f:
                s = l.strip()
                if not s:
                    continue
                uname = re.split(r'[|:]', s)[0].strip().lower()
                if uname == "ahmed":
                    if force_defaults:
                        continue
                    has_ahmed = True
                elif uname == "guest":
                    if force_defaults:
                        continue
                    has_guest = True
                existing.append(l if l.endswith("\n") else l + "\n")

    if force_defaults or not has_ahmed:
        existing.append(f"Ahmed|{sa}|{ha}|ADMIN\n")
    if force_defaults or not has_guest:
        existing.append(f"guest|{sg}|{hg}|GUEST\n")

    with open(USERS_DB, "w", encoding="utf-8") as f:
        f.writelines(existing)

def _match_hash(pw: str, stored: str, salt: str = "") -> bool:
    candidates = {
        pw,
        hashlib.sha256(pw.encode()).hexdigest(),
        hashlib.sha256((pw + "\n").encode()).hexdigest(),
    }
    if salt:
        for combo in (salt + pw, pw + salt, salt + pw + "\n", pw + salt + "\n"):
            candidates.add(hashlib.sha256(combo.encode()).hexdigest())
    return stored in candidates

def verify_credentials(username: str, password: str):
    ensure_auth_seeded(force_defaults=False)
    u_raw = (username or "").strip()
    if not u_raw or not password:
        return None
    for path in (USERS_DB, LEGACY_AUTH):
        if not os.path.exists(path):
            continue
        with open(path, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                sep = "|" if "|" in line else (":" if ":" in line else None)
                if not sep:
                    continue
                parts = [p.strip() for p in line.split(sep)]
                if parts[0].lower() != u_raw.lower():
                    continue
                if len(parts) >= 4:
                    salt, stored_hash, role = parts[1], parts[2], parts[3]
                    if _match_hash(password, stored_hash, salt):
                        return (parts[0], role.upper())
                elif len(parts) == 3:
                    stored, role = parts[1], parts[2]
                    if _match_hash(password, stored):
                        return (parts[0], role.upper())
    return None

def list_rbac_users():
    ensure_auth_seeded(force_defaults=False)
    users = {}
    for path in (LEGACY_AUTH, USERS_DB):
        if not os.path.exists(path):
            continue
        with open(path, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                sep = "|" if "|" in line else (":" if ":" in line else None)
                if not sep:
                    continue
                parts = [p.strip() for p in line.split(sep)]
                if len(parts) >= 3:
                    role = parts[3].upper() if len(parts) >= 4 else parts[2].upper()
                    h_preview = (parts[2] if len(parts) >= 4 else parts[1])[:20] + "..."
                    users[parts[0].lower()] = {
                        "username": parts[0],
                        "role": role,
                        "hash_preview": h_preview
                    }
    return list(users.values())

def upsert_rbac_user(target_user: str, new_password: str, new_role: str, actor_user="Ahmed", actor_role="ADMIN"):
    if actor_role != "ADMIN":
        return {"ok": False, "error": "Permission Denied: Only ADMIN can create or modify RBAC users."}
    target_user = (target_user or "").strip()
    new_role = (new_role or "GUEST").strip().upper()
    if not target_user or not re.match(r'^[a-zA-Z0-9_]+$', target_user):
        return {"ok": False, "error": "Invalid username (use letters, numbers, underscores)."}
    if new_role not in ("ADMIN", "DEVELOPER", "GUEST"):
        return {"ok": False, "error": "Role must be ADMIN, DEVELOPER, or GUEST."}

    push_undo_step(f"Update/Create user '{target_user}' ({new_role})", "auth")
    salt = f"iti{uuid.uuid4().hex[:4]}"
    kept_lines = []
    old_hash = None
    old_salt = salt
    if os.path.exists(USERS_DB):
        with open(USERS_DB, "r", encoding="utf-8", errors="ignore") as f:
            for l in f:
                s = l.strip()
                if not s:
                    continue
                parts = re.split(r'[|:]', s)
                if parts[0].strip().lower() == target_user.lower():
                    if len(parts) >= 4:
                        old_salt, old_hash = parts[1].strip(), parts[2].strip()
                    elif len(parts) == 3:
                        old_hash = parts[1].strip()
                else:
                    kept_lines.append(l if l.endswith("\n") else l + "\n")

    if new_password:
        final_salt = salt
        final_hash = hashlib.sha256((final_salt + new_password).encode()).hexdigest()
    elif old_hash:
        final_salt = old_salt
        final_hash = old_hash
    else:
        return {"ok": False, "error": "Password is required when creating a new user."}

    kept_lines.append(f"{target_user}|{final_salt}|{final_hash}|{new_role}\n")
    with open(USERS_DB, "w", encoding="utf-8") as f:
        f.writelines(kept_lines)
    return {"ok": True, "message": f"User '{target_user}' saved with role {new_role}."}

def delete_rbac_user(target_user: str, actor_user="Ahmed", actor_role="ADMIN"):
    if actor_role != "ADMIN":
        return {"ok": False, "error": "Permission Denied: Only ADMIN can delete users."}
    t_low = (target_user or "").strip().lower()
    if not t_low:
        return {"ok": False, "error": "Username required."}
    if t_low == (actor_user or "").strip().lower():
        return {"ok": False, "error": "You cannot delete your currently logged-in account."}

    push_undo_step(f"Delete user '{target_user}'", "auth")
    for path in (USERS_DB, LEGACY_AUTH):
        if not os.path.exists(path):
            continue
        with open(path, "r", encoding="utf-8", errors="ignore") as f:
            lines = [l for l in f.readlines() if re.split(r'[|:]', l.strip())[0].strip().lower() != t_low]
        with open(path, "w", encoding="utf-8") as f:
            f.writelines(lines)
    return {"ok": True, "message": f"User '{target_user}' deleted."}

# ==================== DATABASE & SCHEMA INSPECTION ====================
def get_databases_info():
    res = []
    if not os.path.isdir(DB_ROOT):
        return res
    for d in sorted(os.listdir(DB_ROOT)):
        dp = os.path.join(DB_ROOT, d)
        if not os.path.isdir(dp) or d.startswith("__"):
            continue
        tbls = sorted([f[:-5] for f in os.listdir(dp) if f.endswith(".meta")])
        total_rows = 0
        for t in tbls:
            dat = os.path.join(dp, f"{t}.data")
            if os.path.exists(dat):
                with open(dat, "r", encoding="utf-8", errors="ignore") as f:
                    total_rows += sum(1 for line in f if line.strip())
        res.append({"name": d, "tables": tbls, "table_count": len(tbls), "row_count": total_rows})
    return res

def parse_db_schema(db_name: str):
    tables = {}
    rels = []
    indexes = []
    views = []
    triggers = []
    if not db_name:
        return {"tables": tables, "relations": rels, "indexes": indexes, "views": views, "triggers": triggers}
    dbp = os.path.join(DB_ROOT, db_name)
    if not os.path.isdir(dbp):
        return {"tables": tables, "relations": rels, "indexes": indexes, "views": views, "triggers": triggers}

    for fn in sorted(os.listdir(dbp)):
        if fn.endswith(".idx"):
            indexes.append(fn[:-4])
        elif fn.endswith(".view"):
            v_sql = open(os.path.join(dbp, fn), "r", encoding="utf-8", errors="ignore").read().strip()
            views.append({"name": fn[:-5], "sql": v_sql})
        elif fn.endswith(".trg") or fn.endswith(".trigger"):
            t_sql = open(os.path.join(dbp, fn), "r", encoding="utf-8", errors="ignore").read().strip()
            triggers.append({"name": os.path.splitext(fn)[0], "sql": t_sql})

    for fn in sorted(os.listdir(dbp)):
        if not fn.endswith(".meta"):
            continue
        t = fn[:-5]
        mp = os.path.join(dbp, fn)
        dp = os.path.join(dbp, f"{t}.data")
        row_count = 0
        if os.path.exists(dp):
            with open(dp, "r", encoding="utf-8", errors="ignore") as f:
                row_count = sum(1 for line in f if line.strip())

        cols = []
        with open(mp, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                fk_line = re.search(r'FOREIGN\s+KEY\s*\(([^)]+)\)\s*REFERENCES\s+([a-zA-Z0-9_]+)(?:\s*\(([^)]+)\))?', line, re.I)
                if fk_line:
                    fk_c = fk_line.group(1).strip()
                    ref_t = fk_line.group(2).strip()
                    ref_c = (fk_line.group(3) or "id").strip()
                    pair = {"from_table": t, "from_col": fk_c, "to_table": ref_t, "to_col": ref_c}
                    if pair not in rels:
                        rels.append(pair)
                    for c in cols:
                        if c["name"] == fk_c:
                            c["fk"] = True
                            c["target"] = f"{ref_t}({ref_c})"
                    continue
                parts = re.split(r'[|:]', line)
                if len(parts) == 1:
                    parts = line.split()
                cname = parts[0].strip()
                ctype = parts[1].strip() if len(parts) > 1 else "str"
                flags = " ".join(parts[2:]).upper()
                is_pk = "PK" in flags or "PRIMARY" in flags
                is_fk = "FK" in flags or "REF" in flags
                is_nn = "NOT NULL" in flags or "NN" in flags or is_pk
                is_uq = "UNIQUE" in flags or "UQ" in flags or is_pk
                fk_target = None
                ref_col = "id"
                m = re.search(r'(?:REFERENCES|REF|FK)\s*[:=(]?\s*([a-zA-Z0-9_]+)(?:\s*\(([^)]+)\))?', flags, re.I)
                if m:
                    fk_target = m.group(1)
                    ref_col = m.group(2) or "id"
                    is_fk = True
                    pair = {"from_table": t, "from_col": cname, "to_table": fk_target, "to_col": ref_col}
                    if pair not in rels:
                        rels.append(pair)
                cols.append({
                    "name": cname, "type": ctype, "pk": is_pk, "fk": is_fk,
                    "not_null": is_nn, "unique": is_uq, "target": f"{fk_target}({ref_col})" if fk_target else None
                })
        tables[t] = {"columns": cols, "row_count": row_count}

    return {"tables": tables, "relations": rels, "indexes": indexes, "views": views, "triggers": triggers}

def _detect_meta_delimiter(meta_path: str) -> str:
    if os.path.exists(meta_path):
        with open(meta_path, "r", encoding="utf-8", errors="ignore") as f:
            for l in f:
                l = l.strip()
                if not l or l.startswith("#") or l.upper().startswith("FOREIGN"):
                    continue
                if ":" in l and "|" not in l:
                    return ":"
                if "|" in l:
                    return "|"
    return "|"

def _write_table_meta(db_name: str, table_name: str, columns: list, relations: list):
    dbp = os.path.join(DB_ROOT, db_name)
    mp = os.path.join(dbp, f"{table_name}.meta")
    delim = _detect_meta_delimiter(mp)
    lines = []
    for c in columns:
        flags = []
        if c.get("pk"):
            flags.append("PK")
        if c.get("not_null") and not c.get("pk"):
            flags.append("NOT NULL")
        if c.get("unique") and not c.get("pk"):
            flags.append("UNIQUE")
        lines.append(f"{c['name']}{delim}{c['type']}{delim}{' '.join(flags)}\n")
    for r in relations:
        if r["from_table"] == table_name:
            lines.append(f"FOREIGN KEY ({r['from_col']}) REFERENCES {r['to_table']}({r['to_col']})\n")
    with open(mp, "w", encoding="utf-8") as f:
        f.writelines(lines)

def get_table_rows(db_name: str, table_name: str):
    schema = parse_db_schema(db_name)
    if table_name not in schema["tables"]:
        return {"columns": [], "rows": []}
    cols = schema["tables"][table_name]["columns"]
    dp = os.path.join(DB_ROOT, db_name, f"{table_name}.data")
    rows = []
    if os.path.exists(dp):
        with open(dp, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.rstrip("\r\n")
                if line.strip():
                    vals = line.split("|")
                    row_obj = {}
                    for i, c in enumerate(cols):
                        row_obj[c["name"]] = vals[i] if i < len(vals) else ""
                    rows.append(row_obj)
    return {"columns": cols, "rows": rows}

# ==================== SQL PREPROCESSOR & STRICT REFERENTIAL INTEGRITY ====================
def _split_top_level(text: str, sep: str = ",") -> list:
    parts = []
    buf = []
    in_sq = False
    in_dq = False
    depth = 0
    for ch in text:
        if ch == "'" and not in_dq:
            in_sq = not in_sq
            buf.append(ch)
        elif ch == '"' and not in_sq:
            in_dq = not in_dq
            buf.append(ch)
        elif not in_sq and not in_dq:
            if ch == "(":
                depth += 1
                buf.append(ch)
            elif ch == ")":
                depth = max(0, depth - 1)
                buf.append(ch)
            elif ch == sep and depth == 0:
                parts.append("".join(buf).strip())
                buf = []
            else:
                buf.append(ch)
        else:
            buf.append(ch)
    if buf:
        parts.append("".join(buf).strip())
    return [p for p in parts if p]

def _unquote(val: str) -> str:
    v = (val or "").strip()
    if (len(v) >= 2 and v[0] == "'" and v[-1] == "'") or (len(v) >= 2 and v[0] == '"' and v[-1] == '"'):
        return v[1:-1].replace("''", "'")
    return v

def _expand_multi_set_updates(sql: str) -> str:
    """Split 'UPDATE t SET a = 1, b = 2 WHERE id = 5' into separate single-column UPDATE statements
    so the Bash engine never merges ', b = 2' into column 'a'."""
    out_lines = []
    for raw_stmt in sql.splitlines():
        st = raw_stmt.strip()
        if not st:
            continue
        m = re.match(r'^UPDATE\s+([a-zA-Z0-9_]+)\s+SET\s+(.+?)(?:\s+WHERE\s+(.+?))?\s*;?\s*$', st, re.I)
        if m:
            tbl = m.group(1)
            set_part = m.group(2)
            where_part = m.group(3)
            assigns = _split_top_level(set_part, ",")
            if len(assigns) > 1:
                for a in assigns:
                    w_str = f" WHERE {where_part}" if where_part else ""
                    out_lines.append(f"UPDATE {tbl} SET {a}{w_str};")
                continue
        out_lines.append(st)
    return "\n".join(out_lines)

def validate_sql_referential_integrity(db_name: str, sql: str):
    """Enforce Foreign Key constraints across INSERT, UPDATE, and DELETE before passing to Bash engine."""
    if not db_name or not sql:
        return True, ""
    sc = parse_db_schema(db_name)
    rels = sc.get("relations") or []
    if not rels:
        return True, ""

    for raw_line in sql.splitlines():
        st = raw_line.strip().rstrip(";")
        if not st or st.startswith("--"):
            continue

        # 1. INSERT INTO table [(cols)] VALUES (vals)
        m_ins = re.match(r'^INSERT\s+INTO\s+([a-zA-Z0-9_]+)\s*(?:\(([^)]+)\))?\s*VALUES\s*\((.+)\)$', st, re.I)
        if m_ins:
            tbl = m_ins.group(1)
            explicit_cols = [c.strip() for c in m_ins.group(2).split(",")] if m_ins.group(2) else None
            vals = [_unquote(v) for v in _split_top_level(m_ins.group(3), ",")]
            if tbl in sc["tables"]:
                t_cols = [c["name"] for c in sc["tables"][tbl]["columns"]]
                col_names = explicit_cols if explicit_cols else t_cols
                row_map = {col_names[i]: vals[i] for i in range(min(len(col_names), len(vals)))}
                for r in rels:
                    if r["from_table"] == tbl and r["from_col"] in row_map:
                        fk_val = row_map[r["from_col"]].strip()
                        if fk_val and fk_val.upper() != "NULL":
                            p_rows = get_table_rows(db_name, r["to_table"])["rows"]
                            valid_p = {str(pr.get(r["to_col"], "")).strip() for pr in p_rows}
                            if fk_val not in valid_p:
                                return False, (
                                    f"Foreign Key Constraint Violation: Value '{fk_val}' in "
                                    f"'{tbl}.{r['from_col']}' does not exist in '{r['to_table']}.{r['to_col']}'."
                                )

        # 2. UPDATE table SET col = val [WHERE ...]
        m_upd = re.match(r'^UPDATE\s+([a-zA-Z0-9_]+)\s+SET\s+([a-zA-Z0-9_]+)\s*=\s*(.+?)(?:\s+WHERE\s+(.+))?$', st, re.I)
        if m_upd:
            tbl = m_upd.group(1)
            col = m_upd.group(2)
            new_val = _unquote(m_upd.group(3)).strip()
            where_clause = m_upd.group(4) or ""
            # Child FK check
            for r in rels:
                if r["from_table"] == tbl and r["from_col"] == col:
                    if new_val and new_val.upper() != "NULL":
                        p_rows = get_table_rows(db_name, r["to_table"])["rows"]
                        valid_p = {str(pr.get(r["to_col"], "")).strip() for pr in p_rows}
                        if new_val not in valid_p:
                            return False, (
                                f"Foreign Key Constraint Violation: Value '{new_val}' in "
                                f"'{tbl}.{col}' does not exist in '{r['to_table']}.{r['to_col']}'."
                            )
            # Parent PK/Unique referenced check
            for r in rels:
                if r["to_table"] == tbl and r["to_col"] == col:
                    p_rows = get_table_rows(db_name, tbl)["rows"]
                    c_rows = get_table_rows(db_name, r["from_table"])["rows"]
                    used_by_child = {str(cr.get(r["from_col"], "")).strip() for cr in c_rows}
                    wm = re.match(r'^([a-zA-Z0-9_]+)\s*=\s*(.+)$', where_clause.strip())
                    for pr in p_rows:
                        if wm and str(pr.get(wm.group(1), "")).strip() != _unquote(wm.group(2)).strip():
                            continue
                        old_pk = str(pr.get(col, "")).strip()
                        if old_pk != new_val and old_pk in used_by_child:
                            return False, (
                                f"Foreign Key Constraint Violation: Cannot modify '{tbl}.{col}' = '{old_pk}' "
                                f"while child table '{r['from_table']}' references it."
                            )

        # 3. DELETE FROM table [WHERE ...]
        m_del = re.match(r'^DELETE\s+FROM\s+([a-zA-Z0-9_]+)(?:\s+WHERE\s+(.+))?$', st, re.I)
        if m_del:
            tbl = m_del.group(1)
            where_clause = (m_del.group(2) or "").strip()
            for r in rels:
                if r["to_table"] == tbl:
                    p_rows = get_table_rows(db_name, tbl)["rows"]
                    c_rows = get_table_rows(db_name, r["from_table"])["rows"]
                    used_by_child = {str(cr.get(r["from_col"], "")).strip() for cr in c_rows}
                    wm = re.match(r'^([a-zA-Z0-9_]+)\s*=\s*(.+)$', where_clause)
                    for pr in p_rows:
                        if wm and str(pr.get(wm.group(1), "")).strip() != _unquote(wm.group(2)).strip():
                            continue
                        pk_val = str(pr.get(r["to_col"], "")).strip()
                        if pk_val in used_by_child:
                            return False, (
                                f"Foreign Key Constraint Violation: Cannot delete record from '{tbl}' "
                                f"({r['to_col']} = '{pk_val}') because '{r['from_table']}' still references it."
                            )

    return True, ""

# ==================== NATIVE BASH ENGINE BRIDGE ====================
def run_sql(db_name: str, sql: str, user: str = "Ahmed", role: str = "ADMIN"):
    prepared = _expand_multi_set_updates(sql)
    if "\n" in prepared:
        return run_sql_script(db_name, prepared, user, role)

    if role == "GUEST" and _is_mutating_sql(prepared):
        return "Permission Denied: GUEST role is strictly read-only.", 1, 0

    ok_fk, fk_err = validate_sql_referential_integrity(db_name, prepared)
    if not ok_fk:
        return fk_err, 1, 0

    env = os.environ.copy()
    env.update({
        "ACTIVE_USER": user or "Ahmed",
        "ACTIVE_ROLE": role or "ADMIN",
        "CURRENT_USER": user or "Ahmed",
        "CURRENT_ROLE": role or "ADMIN",
    })
    t0 = time.time()
    proc = subprocess.run(
        [DBMS_SH, "-d", db_name or "__sys__", "-e", prepared],
        cwd=SCRIPT_DIR, env=env, capture_output=True, text=True
    )
    ms = int((time.time() - t0) * 1000)
    out = strip_ansi((proc.stdout or "") + (proc.stderr or "")).strip()
    return out, proc.returncode, ms

def run_sql_script(db_name: str, script_text: str, user: str = "Ahmed", role: str = "ADMIN"):
    prepared = _expand_multi_set_updates(script_text)
    if role == "GUEST" and _is_mutating_sql(prepared):
        return "Permission Denied: GUEST role is strictly read-only.", 1, 0

    ok_fk, fk_err = validate_sql_referential_integrity(db_name, prepared)
    if not ok_fk:
        return fk_err, 1, 0

    tf = tempfile.NamedTemporaryFile("w", delete=False, suffix=".sql", encoding="utf-8")
    tf.write(prepared.strip() + "\n")
    tf.close()
    try:
        env = os.environ.copy()
        env.update({
            "ACTIVE_USER": user or "Ahmed",
            "ACTIVE_ROLE": role or "ADMIN",
            "CURRENT_USER": user or "Ahmed",
            "CURRENT_ROLE": role or "ADMIN",
        })
        t0 = time.time()
        proc = subprocess.run(
            [DBMS_SH, "-d", db_name or "__sys__", "-e", f"SOURCE '{tf.name}'"],
            cwd=SCRIPT_DIR, env=env, capture_output=True, text=True
        )
        ms = int((time.time() - t0) * 1000)
        out = strip_ansi((proc.stdout or "") + (proc.stderr or "")).strip()
        return out, proc.returncode, ms
    finally:
        if os.path.exists(tf.name):
            os.unlink(tf.name)

def _is_mutating_sql(sql: str) -> bool:
    s = (sql or "").strip().upper()
    if not s:
        return False
    readonly_prefixes = ("SELECT", "SHOW", "DESCRIBE", "DESC", "EXPLAIN", "HELP")
    lines = [l.strip() for l in s.splitlines() if l.strip() and not l.strip().startswith("--")]
    if not lines:
        return False
    return not all(l.startswith(readonly_prefixes) for l in lines)

# ==================== FK & PK OPERATIONS (LINK / EDIT / UNLINK) ====================
def link_tables_fk(db_name: str, child_table: str, child_col: str, parent_table: str, parent_col: str, user="Ahmed", role="ADMIN", record_undo=True):
    if role == "GUEST":
        return {"ok": False, "error": "Permission denied: GUEST role cannot modify schema."}
    if child_table == parent_table:
        return {"ok": False, "error": "Child and parent tables must be different."}
    sc = parse_db_schema(db_name)
    if child_table not in sc["tables"] or parent_table not in sc["tables"]:
        return {"ok": False, "error": "Selected table does not exist."}

    c_cols = sc["tables"][child_table]["columns"]
    p_cols = sc["tables"][parent_table]["columns"]
    c_obj = next((c for c in c_cols if c["name"] == child_col), None)
    p_obj = next((c for c in p_cols if c["name"] == parent_col), None)
    if not c_obj or not p_obj:
        return {"ok": False, "error": "Selected column does not exist."}
    if c_obj["type"] != p_obj["type"]:
        return {"ok": False, "error": f"Type mismatch: {child_table}.{child_col} ({c_obj['type']}) != {parent_table}.{parent_col} ({p_obj['type']})."}

    parent_rows = get_table_rows(db_name, parent_table)["rows"]
    child_rows = get_table_rows(db_name, child_table)["rows"]
    valid_parent_vals = {str(r.get(parent_col, "")).strip() for r in parent_rows}
    for r in child_rows:
        val = str(r.get(child_col, "")).strip()
        if val and val.upper() != "NULL" and val not in valid_parent_vals:
            return {
                "ok": False,
                "error": f"Referential Integrity Violation: value '{val}' in {child_table}.{child_col} does not exist in {parent_table}.{parent_col}."
            }

    if record_undo:
        push_undo_step(f"Link FK {child_table}.{child_col} → {parent_table}.{parent_col}", "db", db_name)

    if not p_obj.get("pk") and not p_obj.get("unique"):
        p_obj["unique"] = True
        _write_table_meta(db_name, parent_table, p_cols, sc["relations"])

    new_rels = [r for r in sc["relations"] if not (r["from_table"] == child_table and r["from_col"] == child_col)]
    new_rels.append({"from_table": child_table, "from_col": child_col, "to_table": parent_table, "to_col": parent_col})
    _write_table_meta(db_name, child_table, c_cols, new_rels)
    append_wal(db_name, user, role, f"ALTER TABLE {child_table} ADD FOREIGN KEY ({child_col}) REFERENCES {parent_table}({parent_col})")
    return {"ok": True, "message": f"Linked {child_table}.{child_col} → {parent_table}.{parent_col} (Foreign Key active)."}

def unlink_table_fk(db_name: str, child_table: str, child_col: str, user="Ahmed", role="ADMIN", record_undo=True):
    if role == "GUEST":
        return {"ok": False, "error": "Permission denied: GUEST role cannot modify schema."}
    sc = parse_db_schema(db_name)
    if child_table not in sc["tables"]:
        return {"ok": False, "error": f"Table '{child_table}' not found."}
    c_cols = sc["tables"][child_table]["columns"]
    exists_fk = any(r["from_table"] == child_table and r["from_col"] == child_col for r in sc["relations"])
    if not exists_fk:
        return {"ok": False, "error": f"No Foreign Key found on {child_table}.{child_col}."}

    if record_undo:
        push_undo_step(f"Unlink FK {child_table}.{child_col}", "db", db_name)

    for c in c_cols:
        if c["name"] == child_col:
            c["fk"] = False
            c["target"] = None
    new_rels = [r for r in sc["relations"] if not (r["from_table"] == child_table and r["from_col"] == child_col)]
    _write_table_meta(db_name, child_table, c_cols, new_rels)
    append_wal(db_name, user, role, f"ALTER TABLE {child_table} DROP FOREIGN KEY ({child_col})")
    return {"ok": True, "message": f"Unlinked Foreign Key on {child_table}.{child_col}."}

def edit_table_fk(db_name: str, old_child_table: str, old_child_col: str, new_child_table: str, new_child_col: str, new_parent_table: str, new_parent_col: str, user="Ahmed", role="ADMIN"):
    if role == "GUEST":
        return {"ok": False, "error": "Permission denied: GUEST role cannot modify schema."}
    sc = parse_db_schema(db_name)
    if new_child_table not in sc["tables"] or new_parent_table not in sc["tables"]:
        return {"ok": False, "error": "Selected table does not exist."}

    push_undo_step(f"Edit FK {old_child_table}.{old_child_col} → {new_child_table}.{new_child_col}", "db", db_name)
    unlink_table_fk(db_name, old_child_table, old_child_col, user, role, record_undo=False)
    res = link_tables_fk(db_name, new_child_table, new_child_col, new_parent_table, new_parent_col, user, role, record_undo=False)
    if not res["ok"]:
        perform_undo(user, role)
        if REDO_STACK:
            dropped = REDO_STACK.pop()
            shutil.rmtree(dropped["dir"], ignore_errors=True)
        return res
    return {"ok": True, "message": f"Updated Foreign Key to {new_child_table}.{new_child_col} → {new_parent_table}.{new_parent_col}."}

def edit_table_column(db_name: str, table_name: str, old_name: str, new_name: str, new_type: str, is_pk: bool, is_nn: bool, is_uq: bool, user="Ahmed", role="ADMIN"):
    if role == "GUEST":
        return {"ok": False, "error": "Permission denied: GUEST role cannot alter columns."}
    new_name = (new_name or "").strip()
    if not new_name or not re.match(r'^[a-zA-Z_][a-zA-Z0-9_]*$', new_name):
        return {"ok": False, "error": "Invalid column name (use letters, numbers, underscores)."}
    sc = parse_db_schema(db_name)
    if table_name not in sc["tables"]:
        return {"ok": False, "error": "Table not found."}
    cols = sc["tables"][table_name]["columns"]
    target = next((c for c in cols if c["name"] == old_name), None)
    if not target:
        return {"ok": False, "error": f"Column '{old_name}' not found."}
    if new_name != old_name and any(c["name"] == new_name for c in cols):
        return {"ok": False, "error": f"Column '{new_name}' already exists in '{table_name}'."}

    if target.get("pk") and not is_pk and not is_uq:
        ref_by = [r for r in sc["relations"] if r["to_table"] == table_name and r["to_col"] == old_name]
        if ref_by:
            r0 = ref_by[0]
            return {
                "ok": False,
                "error": f"Cannot remove PK from '{table_name}.{old_name}' because Foreign Key '{r0['from_table']}.{r0['from_col']}' references it. Unlink that FK first."
            }

    rows = get_table_rows(db_name, table_name)["rows"]
    if new_type in ("int", "float"):
        for r in rows:
            v = str(r.get(old_name, "")).strip()
            if v and v.upper() != "NULL":
                try:
                    int(v) if new_type == "int" else float(v)
                except ValueError:
                    return {"ok": False, "error": f"Cannot convert column to '{new_type}': existing value '{v}' is not numeric."}

    if is_pk or is_nn:
        for r in rows:
            v = str(r.get(old_name, "")).strip()
            if not v or v.upper() == "NULL":
                return {"ok": False, "error": f"Cannot enforce PK/NOT NULL on '{old_name}': table contains empty/NULL values."}
    if is_pk or is_uq:
        seen = set()
        for r in rows:
            v = str(r.get(old_name, "")).strip()
            if v in seen:
                return {"ok": False, "error": f"Cannot enforce PK/UNIQUE on '{old_name}': duplicate value '{v}' exists."}
            seen.add(v)

    push_undo_step(f"Edit column {table_name}.{old_name} → {new_name}", "db", db_name)

    target["name"] = new_name
    target["type"] = new_type
    target["pk"] = bool(is_pk)
    target["not_null"] = bool(is_nn or is_pk)
    target["unique"] = bool(is_uq or is_pk)

    rels = sc["relations"]
    for r in rels:
        if r["from_table"] == table_name and r["from_col"] == old_name:
            r["from_col"] = new_name
        if r["to_table"] == table_name and r["to_col"] == old_name:
            r["to_col"] = new_name

    _write_table_meta(db_name, table_name, cols, rels)

    if old_name != new_name:
        for other_t in sc["tables"]:
            if other_t != table_name and any(r["from_table"] == other_t and r["to_table"] == table_name for r in rels):
                _write_table_meta(db_name, other_t, sc["tables"][other_t]["columns"], rels)

        dbp = os.path.join(DB_ROOT, db_name)
        old_idx = os.path.join(dbp, f"{table_name}_{old_name}.idx")
        new_idx = os.path.join(dbp, f"{table_name}_{new_name}.idx")
        if os.path.exists(old_idx):
            os.rename(old_idx, new_idx)

    append_wal(db_name, user, role, f"ALTER TABLE {table_name} MODIFY COLUMN {old_name} -> {new_name} ({new_type})")
    return {"ok": True, "message": f"Column '{old_name}' updated to '{new_name}' ({new_type})."}

def drop_table_column(db_name: str, table_name: str, col_name: str, user="Ahmed", role="ADMIN"):
    if role == "GUEST":
        return {"ok": False, "error": "Permission denied: GUEST role cannot drop columns."}
    sc = parse_db_schema(db_name)
    if table_name not in sc["tables"]:
        return {"ok": False, "error": "Table not found."}
    cols = sc["tables"][table_name]["columns"]
    if len(cols) <= 1:
        return {"ok": False, "error": "Cannot drop the only remaining column in a table."}
    idx = next((i for i, c in enumerate(cols) if c["name"] == col_name), -1)
    if idx == -1:
        return {"ok": False, "error": "Column not found."}

    col_obj = cols[idx]

    # 1. Block if referenced by an external Foreign Key
    ref_by = [r for r in sc["relations"] if r["to_table"] == table_name and r["to_col"] == col_name]
    if ref_by:
        r0 = ref_by[0]
        return {
            "ok": False,
            "error": f"Cannot drop column '{table_name}.{col_name}' because Foreign Key '{r0['from_table']}.{r0['from_col']}' references it. Unlink that Foreign Key first."
        }

    # 2. Block if this column itself has an active Foreign Key
    own_fk = [r for r in sc["relations"] if r["from_table"] == table_name and r["from_col"] == col_name]
    if own_fk:
        return {
            "ok": False,
            "error": f"Cannot drop column '{table_name}.{col_name}' while it is linked as a Foreign Key. Unlink the Foreign Key first."
        }

    # 3. Block dropping a Primary Key column directly
    if col_obj.get("pk"):
        return {
            "ok": False,
            "error": f"Cannot drop Primary Key column '{table_name}.{col_name}'. Uncheck 'Primary Key (PK)' in 'Edit / PK' first."
        }

    push_undo_step(f"Drop column {table_name}.{col_name}", "db", db_name)

    new_cols = [c for i, c in enumerate(cols) if i != idx]
    _write_table_meta(db_name, table_name, new_cols, sc["relations"])

    dbp = os.path.join(DB_ROOT, db_name)
    dp = os.path.join(dbp, f"{table_name}.data")
    if os.path.exists(dp):
        new_lines = []
        with open(dp, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.rstrip("\r\n")
                if line.strip():
                    parts = line.split("|")
                    kept = [v for i, v in enumerate(parts) if i != idx]
                    new_lines.append("|".join(kept) + "\n")
        with open(dp, "w", encoding="utf-8") as f:
            f.writelines(new_lines)

    idx_f = os.path.join(dbp, f"{table_name}_{col_name}.idx")
    if os.path.exists(idx_f):
        os.remove(idx_f)

    append_wal(db_name, user, role, f"ALTER TABLE {table_name} DROP COLUMN {col_name}")
    return {"ok": True, "message": f"Dropped column '{col_name}' from '{table_name}'."}

def rename_table(db_name: str, old_table: str, new_table: str, user="Ahmed", role="ADMIN"):
    if role == "GUEST":
        return {"ok": False, "error": "Permission denied: GUEST role cannot rename tables."}
    new_table = (new_table or "").strip()
    if not new_table or not re.match(r'^[a-zA-Z_][a-zA-Z0-9_]*$', new_table):
        return {"ok": False, "error": "Invalid table name (use letters, numbers, underscores)."}
    sc = parse_db_schema(db_name)
    if old_table not in sc["tables"]:
        return {"ok": False, "error": "Table not found."}
    if new_table in sc["tables"]:
        return {"ok": False, "error": f"Table '{new_table}' already exists."}

    push_undo_step(f"Rename table {old_table} → {new_table}", "db", db_name)
    dbp = os.path.join(DB_ROOT, db_name)
    for ext in (".meta", ".data"):
        p1 = os.path.join(dbp, old_table + ext)
        p2 = os.path.join(dbp, new_table + ext)
        if os.path.exists(p1):
            os.rename(p1, p2)
    for fn in os.listdir(dbp):
        if fn.startswith(old_table + "_") and fn.endswith(".idx"):
            os.rename(os.path.join(dbp, fn), os.path.join(dbp, new_table + fn[len(old_table):]))

    rels = sc["relations"]
    for r in rels:
        if r["from_table"] == old_table:
            r["from_table"] = new_table
        if r["to_table"] == old_table:
            r["to_table"] = new_table
    sc_new = parse_db_schema(db_name)
    for t_name, t_info in sc_new["tables"].items():
        _write_table_meta(db_name, t_name, t_info["columns"], rels)

    append_wal(db_name, user, role, f"ALTER TABLE {old_table} RENAME TO {new_table}")
    return {"ok": True, "message": f"Table '{old_table}' renamed to '{new_table}'."}

def seed_demo_database(user="Ahmed", role="ADMIN"):
    if role == "GUEST":
        return {"ok": False, "error": "Permission denied: GUEST role cannot create databases."}
    db = "Company_Demo"
    push_undo_step(f"Load Sample Database ({db})", "db", db)
    dbp = os.path.join(DB_ROOT, db)
    shutil.rmtree(dbp, ignore_errors=True)
    os.makedirs(dbp, exist_ok=True)
    # Create all 3 tables cleanly without inline FK syntax so Bash engine creates every table
    script = """
    CREATE TABLE departments (dept_id int PK, dept_name str, location str, budget float);
    CREATE TABLE employees (emp_id int PK, full_name str, job_title str, salary float, dept_id int);
    CREATE TABLE projects (proj_id int PK, proj_name str, status str, dept_id int);
    INSERT INTO departments VALUES (10, 'AI & Data Science', 'Alexandria', 450000);
    INSERT INTO departments VALUES (20, 'Cloud & DevOps', 'Cairo', 380000);
    INSERT INTO departments VALUES (30, 'Cybersecurity', 'Smart Village', 520000);
    INSERT INTO employees VALUES (101, 'Ahmed ElAraby', 'Lead AI Engineer', 42000, 10);
    INSERT INTO employees VALUES (102, 'Sara Mahmoud', 'ML Researcher', 36000, 10);
    INSERT INTO employees VALUES (103, 'Omar Hassan', 'DevOps Architect', 39000, 20);
    INSERT INTO employees VALUES (104, 'Nourhan Adel', 'Security Analyst', 41000, 30);
    INSERT INTO employees VALUES (105, 'Youssef Tarek', 'Backend Engineer', 34000, 20);
    INSERT INTO projects VALUES (501, 'BashQL Enterprise Engine', 'Active', 10);
    INSERT INTO projects VALUES (502, 'Zero-Trust Cloud Mesh', 'Active', 30);
    INSERT INTO projects VALUES (503, 'Automated CI/CD Pipeline', 'Completed', 20);
    CREATE INDEX employees(emp_id);
    """
    out, rc, ms = run_sql_script(db, script, user, role)
    # Register Foreign Keys properly on both child tables
    link_tables_fk(db, "employees", "dept_id", "departments", "dept_id", user, role, record_undo=False)
    link_tables_fk(db, "projects", "dept_id", "departments", "dept_id", user, role, record_undo=False)
    return {"ok": True, "db": db, "output": out, "rc": rc, "ms": ms}

# ==================== SELF-TEST SUITE ====================
def run_integration_tests():
    print("=== BashQL Full-Stack Studio v3.3 Automated Test Suite ===")
    ensure_auth_seeded(force_defaults=True)
    passed = failed = 0
    def check(name, cond, detail=""):
        nonlocal passed, failed
        if cond:
            print(f"[PASS] {name}")
            passed += 1
        else:
            print(f"[FAIL] {name} -> {detail}")
            failed += 1

    check("1. RBAC Login accepts ADMIN (Ahmed / ahmed)", verify_credentials("Ahmed", "ahmed") == ("Ahmed", "ADMIN"))
    check("2. RBAC Login accepts GUEST (guest / ahmed)", verify_credentials("guest", "ahmed") == ("guest", "GUEST"))
    check("3. RBAC Login rejects invalid password", verify_credentials("Ahmed", "wrongpass") is None)

    test_db = "__gui_qa_tmp__"
    test_db_path = os.path.join(DB_ROOT, test_db)
    shutil.rmtree(test_db_path, ignore_errors=True)
    os.makedirs(test_db_path, exist_ok=True)
    try:
        run_sql(test_db, "CREATE TABLE department (dept_id int PK, dept_name str)")
        run_sql(test_db, "CREATE TABLE employee (emp_id int PK, emp_name str, dept_id int)")
        run_sql(test_db, "INSERT INTO department VALUES (10, 'Engineering')")
        run_sql(test_db, "INSERT INTO employee VALUES (1, 'Ahmed', 10)")

        lk = link_tables_fk(test_db, "employee", "dept_id", "department", "dept_id")
        sc = parse_db_schema(test_db)
        check("4. Link existing tables (Foreign Key + Referential Integrity)", lk["ok"] and len(sc["relations"]) == 1, str(lk))

        # Test FK violation on INSERT 999
        out_fk_ins, rc_fk_ins, _ = run_sql(test_db, "INSERT INTO employee VALUES (2, 'Sara', 999)")
        check("5. Block INSERT with non-existent Foreign Key (999)", rc_fk_ins != 0 and "Foreign Key Constraint Violation" in out_fk_ins, out_fk_ins)

        # Test blocking DROP of referenced PK column
        dr_pk = drop_table_column(test_db, "department", "dept_id")
        check("6. Block DROP of referenced Primary Key column", not dr_pk["ok"] and "Unlink" in dr_pk["error"], str(dr_pk))

        # Test multi-column UPDATE fix
        run_sql(test_db, "INSERT INTO department VALUES (20, 'AI Lab')")
        run_sql(test_db, "UPDATE employee SET emp_name = 'Ahmed ElAraby', dept_id = 20 WHERE emp_id = 1")
        emp_rows = get_table_rows(test_db, "employee")["rows"]
        check("7. Multi-column UPDATE cleanly updates each column separately", emp_rows[0]["emp_name"] == "Ahmed ElAraby" and emp_rows[0]["dept_id"] == "20", str(emp_rows))

        ulk = unlink_table_fk(test_db, "employee", "dept_id")
        sc_after_ulk = parse_db_schema(test_db)
        check("8. Unlink Foreign Key removes relationship cleanly", ulk["ok"] and len(sc_after_ulk["relations"]) == 0, str(ulk))

        u_res = perform_undo()
        sc_restored = parse_db_schema(test_db)
        check("9. Global Undo restores unlinked Foreign Key", u_res["ok"] and len(sc_restored["relations"]) == 1, str(u_res))

        out_tx, _, _ = run_sql_script(test_db, "BEGIN;\nDELETE FROM employee WHERE emp_id = 1;\nROLLBACK;")
        rows_tx = get_table_rows(test_db, "employee")
        check("10. Engine ACID Transaction ROLLBACK preservation", len(rows_tx["rows"]) == 1, out_tx)
    finally:
        shutil.rmtree(test_db_path, ignore_errors=True)
        UNDO_STACK.clear()
        REDO_STACK.clear()

    print(f"\nIntegration Summary: {passed} PASSED | {failed} FAILED")
    return failed == 0

if "--test" in ARGS:
    ok = run_integration_tests()
    sys.exit(0 if ok else 1)

# ==================== HTML5 / CSS3 / JS SPA APPLICATION ====================
HTML_APP = r"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>BashQL Studio v3.3 — Enterprise Relational DBMS</title>
<style>
  :root {
    --bg-dark: #090e1a;
    --bg-panel: #111827;
    --bg-card: #1e293b;
    --bg-input: #0b1221;
    --border: #2a374b;
    --accent: #3b82f6;
    --accent-hv: #2563eb;
    --emerald: #10b981;
    --amber: #f59e0b;
    --rose: #ef4444;
    --cyan: #38bdf8;
    --purple: #a855f7;
    --txt: #f8fafc;
    --muted: #94a3b8;
  }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body {
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Inter, sans-serif;
    background: var(--bg-dark);
    color: var(--txt);
    height: 100vh;
    overflow: hidden;
    display: flex;
    flex-direction: column;
  }
  button, select, input, textarea { font-family: inherit; }
  .btn {
    border: 1px solid transparent;
    border-radius: 8px;
    padding: 8px 14px;
    font-size: 13px;
    font-weight: 600;
    cursor: pointer;
    display: inline-flex;
    align-items: center;
    gap: 6px;
    transition: all 0.15s ease;
    background: var(--bg-card);
    color: var(--txt);
  }
  .btn:hover:not(:disabled) { filter: brightness(1.14); transform: translateY(-1px); }
  .btn:active:not(:disabled) { transform: translateY(0); }
  .btn:disabled { opacity: 0.4; cursor: not-allowed; }
  .btn-primary { background: var(--accent); color: #fff; }
  .btn-emerald { background: var(--emerald); color: #052e16; }
  .btn-amber { background: rgba(245,158,11,0.16); color: var(--amber); border-color: rgba(245,158,11,0.35); }
  .btn-rose { background: rgba(239,68,68,0.16); color: var(--rose); border-color: rgba(239,68,68,0.35); }
  .btn-cyan { background: rgba(56,189,248,0.15); color: var(--cyan); border-color: rgba(56,189,248,0.35); }
  .btn-sm { padding: 5px 10px; font-size: 12px; border-radius: 6px; }

  .input, .select, .textarea {
    background: var(--bg-input);
    color: var(--txt);
    border: 1px solid var(--border);
    border-radius: 8px;
    padding: 9px 12px;
    font-size: 13px;
    outline: none;
    transition: border-color 0.15s;
  }
  .input:focus, .select:focus, .textarea:focus { border-color: var(--cyan); }
  .mono { font-family: "Cascadia Code", "Fira Code", Consolas, monospace; }

  /* PROMINENT FLOATING ALERT BANNER (CENTER-TOP) */
  #floatingAlert {
    position: fixed;
    top: 70px;
    left: 50%;
    transform: translateX(-50%);
    z-index: 9999;
    min-width: 420px;
    max-width: 88vw;
    padding: 14px 18px;
    border-radius: 12px;
    display: none;
    align-items: flex-start;
    justify-content: space-between;
    gap: 14px;
    box-shadow: 0 20px 50px rgba(0,0,0,0.8);
    animation: slideDown 0.2s ease;
  }
  #floatingAlert.show { display: flex; }
  #floatingAlert.err {
    background: #2b0b12;
    border: 2px solid var(--rose);
    color: #fecdd3;
  }
  #floatingAlert.ok {
    background: #06281e;
    border: 2px solid var(--emerald);
    color: #a7f3d0;
  }
  @keyframes slideDown {
    from { opacity: 0; transform: translate(-50%, -14px); }
    to { opacity: 1; transform: translate(-50%, 0); }
  }

  /* INLINE MODAL ALERT BOX */
  .modal-alert {
    display: none;
    background: rgba(239, 68, 68, 0.16);
    border: 1.5px solid var(--rose);
    color: #fecdd3;
    border-radius: 9px;
    padding: 10px 14px;
    font-size: 13px;
    font-weight: 600;
    margin-bottom: 12px;
    line-height: 1.45;
  }
  .modal-alert.show { display: block; }

  #loginScreen {
    position: fixed; inset: 0;
    background: radial-gradient(circle at 20% 20%, #172554 0%, var(--bg-dark) 55%);
    display: flex; align-items: center; justify-content: center;
    z-index: 100;
  }
  .login-card {
    width: 460px; max-width: 94vw;
    background: var(--bg-panel);
    border: 1px solid var(--border);
    border-radius: 16px;
    padding: 36px;
    box-shadow: 0 25px 60px rgba(0,0,0,0.65);
  }
  .badge {
    display: inline-flex; align-items: center; gap: 5px;
    padding: 3px 9px; border-radius: 999px;
    font-size: 11px; font-weight: 700; letter-spacing: 0.4px;
  }
  .badge-admin { background: rgba(16,185,129,0.16); color: var(--emerald); border: 1px solid rgba(16,185,129,0.35); }
  .badge-dev { background: rgba(56,189,248,0.16); color: var(--cyan); border: 1px solid rgba(56,189,248,0.35); }
  .badge-guest { background: rgba(245,158,11,0.16); color: var(--amber); border: 1px solid rgba(245,158,11,0.35); }
  .badge-pk { background: rgba(245,158,11,0.2); color: var(--amber); }
  .badge-fk { background: rgba(56,189,248,0.2); color: var(--cyan); }

  .topbar {
    height: 58px;
    background: var(--bg-panel);
    border-bottom: 1px solid var(--border);
    display: flex; align-items: center; justify-content: space-between;
    padding: 0 18px;
    flex-shrink: 0;
    gap: 10px;
  }
  .topbar-left, .topbar-right { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
  .brand { font-size: 17px; font-weight: 800; color: var(--cyan); display: flex; align-items: center; gap: 8px; }
  .db-pill {
    display: flex; align-items: center; gap: 6px;
    background: var(--bg-card); border: 1px solid var(--border);
    padding: 4px 10px; border-radius: 10px;
  }

  .workspace { display: flex; flex: 1; overflow: hidden; }
  .sidebar {
    width: 245px; background: var(--bg-panel); border-right: 1px solid var(--border);
    display: flex; flex-direction: column; padding: 14px 10px; flex-shrink: 0;
  }
  .nav-group-lbl {
    font-size: 10px; font-weight: 700; color: var(--muted);
    letter-spacing: 0.8px; padding: 8px 12px 6px; text-transform: uppercase;
  }
  .nav-item {
    display: flex; align-items: center; gap: 10px;
    padding: 10px 12px; border-radius: 9px; margin-bottom: 3px;
    font-size: 13px; font-weight: 600; color: var(--muted);
    cursor: pointer; transition: all 0.14s; border: none; background: transparent; width: 100%; text-align: left;
  }
  .nav-item:hover { background: var(--bg-card); color: var(--txt); }
  .nav-item.active { background: var(--accent); color: #fff; box-shadow: 0 4px 14px rgba(59,130,246,0.35); }
  .sidebar-footer {
    margin-top: auto; background: var(--bg-card); border: 1px solid var(--border);
    border-radius: 10px; padding: 12px; font-size: 12px; color: var(--muted); line-height: 1.6;
  }

  .main-content { flex: 1; overflow-y: auto; padding: 22px 26px; }
  .page { display: none; animation: fadeIn 0.16s ease; }
  .page.active { display: block; }
  @keyframes fadeIn { from { opacity: 0; transform: translateY(4px); } to { opacity: 1; transform: translateY(0); } }

  .page-header {
    display: flex; align-items: center; justify-content: space-between;
    margin-bottom: 18px; flex-wrap: wrap; gap: 10px;
  }
  .page-title { font-size: 20px; font-weight: 800; }
  .page-sub { font-size: 13px; color: var(--muted); margin-top: 2px; }

  .card {
    background: var(--bg-panel); border: 1px solid var(--border);
    border-radius: 12px; padding: 18px; margin-bottom: 16px;
  }
  .grid-2 { display: grid; grid-template-columns: repeat(2, 1fr); gap: 16px; }
  .grid-3 { display: grid; grid-template-columns: repeat(3, 1fr); gap: 16px; }
  .grid-4 { display: grid; grid-template-columns: repeat(4, 1fr); gap: 14px; }
  @media (max-width: 1050px) { .grid-4, .grid-3, .grid-2 { grid-template-columns: 1fr; } }

  .stat-card {
    background: var(--bg-panel); border: 1px solid var(--border); border-radius: 12px; padding: 16px 18px;
  }
  .stat-val { font-size: 26px; font-weight: 800; color: var(--cyan); margin: 4px 0; }
  .stat-lbl { font-size: 12px; color: var(--muted); font-weight: 600; }

  .action-tile {
    background: var(--bg-card); border: 1px solid var(--border); border-radius: 12px;
    padding: 16px; cursor: pointer; transition: all 0.16s; text-align: left;
  }
  .action-tile:hover { border-color: var(--cyan); transform: translateY(-2px); }

  .table-wrap { overflow-x: auto; border: 1px solid var(--border); border-radius: 10px; }
  table { width: 100%; border-collapse: collapse; font-size: 13px; }
  th {
    background: var(--bg-card); color: var(--cyan); text-align: left;
    padding: 10px 14px; font-weight: 700; border-bottom: 1px solid var(--border); white-space: nowrap;
  }
  td { padding: 9px 14px; border-bottom: 1px solid rgba(42,55,75,0.55); }
  tr:hover td { background: rgba(59,130,246,0.06); }

  .console-box {
    background: var(--bg-input); border: 1px solid var(--border); border-radius: 10px;
    padding: 14px; font-family: "Cascadia Code", Consolas, monospace; font-size: 13px;
    color: #e2e8f0; white-space: pre-wrap; overflow-x: auto; max-height: 360px; overflow-y: auto; line-height: 1.5;
  }

  #erdViewport {
    position: relative; width: 100%; height: 470px;
    background-color: #060b16;
    background-image: radial-gradient(#1e293b 1px, transparent 1px);
    background-size: 24px 24px;
    border: 1px solid var(--border); border-radius: 12px; overflow: hidden;
  }
  #erdLines { position: absolute; inset: 0; width: 100%; height: 100%; pointer-events: none; }
  .erd-entity {
    position: absolute; width: 255px; background: var(--bg-panel);
    border: 2px solid var(--accent); border-radius: 10px;
    box-shadow: 0 12px 30px rgba(0,0,0,0.55); cursor: grab; user-select: none;
  }
  .erd-entity:active { cursor: grabbing; border-color: var(--cyan); z-index: 20; }
  .erd-head {
    background: var(--accent); color: #fff; font-weight: 800; font-size: 13px;
    padding: 8px 12px; border-radius: 7px 7px 0 0; display: flex; justify-content: space-between;
  }
  .erd-col {
    display: flex; align-items: center; justify-content: space-between;
    padding: 6px 12px; border-bottom: 1px solid rgba(42,55,75,0.5); font-size: 12px;
  }

  .modal-backdrop {
    position: fixed; inset: 0; background: rgba(2,6,23,0.78);
    display: none; align-items: center; justify-content: center; z-index: 200;
  }
  .modal-backdrop.open { display: flex; }
  .modal-box {
    background: var(--bg-panel); border: 1px solid var(--border); border-radius: 14px;
    width: 600px; max-width: 94vw; max-height: 88vh; overflow-y: auto; padding: 24px;
    box-shadow: 0 25px 60px rgba(0,0,0,0.7);
  }

  .statusbar {
    height: 30px; background: var(--bg-panel); border-top: 1px solid var(--border);
    padding: 0 18px; display: flex; align-items: center; justify-content: space-between;
    font-size: 12px; color: var(--emerald); flex-shrink: 0;
  }
</style>
</head>
<body>

<!-- ==================== PROMINENT FLOATING ALERT ==================== -->
<div id="floatingAlert" role="alert">
  <div style="display:flex;align-items:flex-start;gap:10px;">
    <span id="floatingAlertIcon" style="font-size:20px;line-height:1;">⚠️</span>
    <div>
      <div id="floatingAlertTitle" style="font-weight:800;font-size:14px;margin-bottom:2px;">Notice</div>
      <div id="floatingAlertText" style="font-size:13px;line-height:1.4;"></div>
    </div>
  </div>
  <button onclick="hideFloatingAlert()" style="background:none;border:none;color:inherit;font-size:16px;font-weight:800;cursor:pointer;">✕</button>
</div>

<!-- ==================== LOGIN SCREEN ==================== -->
<div id="loginScreen">
  <div class="login-card">
    <div style="display:flex;align-items:center;justify-content:space-between;margin-bottom:6px;">
      <span style="font-size:24px;font-weight:800;color:var(--cyan);">⚡ BashQL Studio v3.3</span>
      <span class="badge badge-dev">ENTERPRISE</span>
    </div>
    <p style="font-size:13px;color:var(--muted);margin-bottom:22px;">
      Relational Database Management System — Role-Based Dashboards, PK/FK Integrity &amp; Undo/Redo
    </p>

    <div style="margin-bottom:14px;">
      <label style="display:block;font-size:11px;font-weight:700;color:var(--muted);margin-bottom:6px;">USERNAME</label>
      <input id="loginUser" class="input" style="width:100%;" placeholder="Ahmed or guest" value="Ahmed" autocomplete="off">
    </div>
    <div style="margin-bottom:12px;">
      <div style="display:flex;justify-content:space-between;margin-bottom:6px;">
        <label style="font-size:11px;font-weight:700;color:var(--muted);">PASSWORD</label>
        <button type="button" onclick="toggleLoginPw()" style="background:none;border:none;color:var(--cyan);font-size:12px;font-weight:600;cursor:pointer;" id="pwEye">Show</button>
      </div>
      <input id="loginPass" type="password" class="input" style="width:100%;" placeholder="Enter password (ahmed)" onkeydown="if(event.key==='Enter')submitLogin()">
    </div>
    <div id="loginErr" style="color:var(--rose);font-size:12px;min-height:18px;margin-bottom:10px;"></div>

    <button class="btn btn-primary" style="width:100%;justify-content:center;padding:11px;font-size:14px;" onclick="submitLogin()">
      Sign In with SHA-256 Auth
    </button>

    <div style="margin-top:20px;padding-top:16px;border-top:1px solid var(--border);">
      <div style="font-size:11px;font-weight:700;color:var(--muted);text-align:center;margin-bottom:10px;">
        INSTANT ONE-CLICK ACCESS (PASSWORD: ahmed)
      </div>
      <div style="display:grid;grid-template-columns:1fr 1fr;gap:10px;">
        <button class="btn btn-emerald" style="justify-content:center;" onclick="quickLogin('Ahmed','ahmed')">
          👑 ADMIN (Ahmed)
        </button>
        <button class="btn btn-cyan" style="justify-content:center;" onclick="quickLogin('guest','ahmed')">
          👁 GUEST (guest)
        </button>
      </div>
    </div>
  </div>
</div>

<!-- ==================== TOP HEADER ==================== -->
<header class="topbar">
  <div class="topbar-left">
    <div class="brand">⚡ BashQL Studio <span style="font-size:11px;color:var(--muted);font-weight:600;">v3.3</span></div>
    <div class="db-pill">
      <span style="font-size:11px;font-weight:700;color:var(--muted);">DB:</span>
      <select id="dbSelect" class="select" style="padding:4px 8px;font-weight:700;" onchange="switchDb(this.value)"></select>
      <button class="btn btn-sm admin-dev-only" onclick="openRenameDbModal()" title="Rename Active Database">✏️</button>
      <button class="btn btn-primary btn-sm admin-dev-only" onclick="openNewDbModal()">+ New DB</button>
      <button class="btn btn-amber btn-sm admin-dev-only" onclick="loadDemoDb()">✨ Demo DB</button>
    </div>
  </div>
  <div class="topbar-right">
    <button id="undoBtn" class="btn btn-amber btn-sm admin-dev-only" onclick="triggerUndo()" disabled title="Undo last action (Ctrl+Z)">↩ Undo (0)</button>
    <button id="redoBtn" class="btn btn-cyan btn-sm admin-dev-only" onclick="triggerRedo()" disabled title="Redo action">↪ Redo (0)</button>
    <span id="userBadge" class="badge badge-admin">Ahmed • ADMIN</span>
    <button class="btn btn-sm" onclick="openHelpModal()">❓ Guide</button>
    <button class="btn btn-sm" onclick="toggleFullscreen()">⛶</button>
    <button class="btn btn-amber btn-sm" onclick="logout()">Logout</button>
    <button class="btn btn-rose btn-sm" onclick="shutdownApp()">✕ Exit</button>
  </div>
</header>

<!-- ==================== WORKSPACE ==================== -->
<div class="workspace">
  <aside class="sidebar">
    <div class="nav-group-lbl">Getting Started</div>
    <button class="nav-item active" data-page="home" onclick="nav('home')">🏠 Overview &amp; Quick Start</button>

    <div class="nav-group-lbl" id="navToolsLbl">No-Code Visual Tools</div>
    <button class="nav-item" id="navSchemaBtn" data-page="schema" onclick="nav('schema')">📐 Visual Table, PK &amp; FK</button>
    <button class="nav-item" id="navBrowserBtn" data-page="browser" onclick="nav('browser')">📊 Data Grid &amp; CRUD</button>
    <button class="nav-item" data-page="erd" onclick="nav('erd')">🗺️ Visual ERD Diagram</button>

    <div class="nav-group-lbl">SQL &amp; Querying</div>
    <button class="nav-item" id="navSqlBtn" data-page="sql" onclick="nav('sql')">💻 SQL Studio &amp; JOIN Builder</button>

    <div class="nav-group-lbl admin-dev-only">Enterprise &amp; Admin</div>
    <button class="nav-item admin-dev-only" data-page="enterprise" onclick="nav('enterprise')">🚀 Indexes, EXPLAIN &amp; ACID</button>
    <button class="nav-item admin-dev-only" data-page="security" onclick="nav('security')">🛡️ RBAC, WAL, Backup &amp; QA</button>

    <div class="sidebar-footer" id="sidebarStats">
      Loading engine stats...
    </div>
  </aside>

  <main class="main-content">

    <!-- PAGE 0: HOME (TAILORED PER ROLE) -->
    <section id="page-home" class="page active">
      <div class="page-header">
        <div>
          <h1 class="page-title" id="homeWelcomeTitle">Welcome to BashQL Studio</h1>
          <p class="page-sub" id="homeWelcomeSub">Every action across all modules supports Edit, Delete, and instant multi-step Undo/Redo.</p>
        </div>
        <div class="admin-dev-only" style="display:flex;gap:8px;">
          <button class="btn btn-amber" onclick="loadDemoDb()">✨ 1-Click Sample Database (Company_Demo)</button>
          <button class="btn btn-primary" onclick="openNewDbModal()">+ Create Blank Database</button>
        </div>
      </div>

      <!-- GUEST DEDICATED ROLE BANNER -->
      <div id="guestRoleBanner" class="card" style="display:none;border-color:var(--amber);background:rgba(245,158,11,0.08);">
        <div style="display:flex;align-items:center;gap:12px;">
          <span style="font-size:26px;">👁️</span>
          <div>
            <strong style="color:var(--amber);font-size:15px;">Guest Read-Only Workspace</strong>
            <p style="font-size:13px;color:var(--txt);margin-top:3px;">
              Your account role is <strong>GUEST</strong>. Write operations, database creation, schema editing, and administration tools are hidden. You can inspect schemas, explore the Visual ERD, filter &amp; export data to CSV, and run read-only <code>SELECT</code> / <code>EXPLAIN</code> queries.
            </p>
          </div>
        </div>
      </div>

      <!-- DEVELOPER DEDICATED ROLE BANNER -->
      <div id="devRoleBanner" class="card" style="display:none;border-color:var(--cyan);background:rgba(56,189,248,0.08);">
        <div style="display:flex;align-items:center;gap:12px;">
          <span style="font-size:26px;">🛠️</span>
          <div>
            <strong style="color:var(--cyan);font-size:15px;">Developer Engineering Workspace</strong>
            <p style="font-size:13px;color:var(--txt);margin-top:3px;">
              Your account role is <strong>DEVELOPER</strong>. You have full access to design tables, PK/FK constraints, CRUD data, run SQL &amp; ACID transactions, and create indexes/views. User account administration and database deletion are reserved for <strong>ADMIN</strong>.
            </p>
          </div>
        </div>
      </div>

      <div class="grid-4" style="margin-bottom:20px;">
        <div class="stat-card"><div class="stat-lbl">TOTAL DATABASES</div><div class="stat-val" id="statDbs">0</div></div>
        <div class="stat-card"><div class="stat-lbl">TABLES IN ACTIVE DB</div><div class="stat-val" id="statTbls">0</div></div>
        <div class="stat-card"><div class="stat-lbl">RECORDS IN ACTIVE DB</div><div class="stat-val" id="statRows">0</div></div>
        <div class="stat-card"><div class="stat-lbl">SESSION ACCESS ROLE</div><div class="stat-val" id="statRole" style="font-size:20px;padding-top:4px;">ADMIN</div></div>
      </div>

      <div class="card">
        <h3 style="margin-bottom:12px;font-size:15px;" id="quickActionsHeading">Quick Actions — Choose How You Want to Work</h3>
        <div class="grid-3" id="quickActionsGrid"></div>
      </div>

      <div class="card">
        <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px;">
          <h3 style="font-size:15px;">Databases on Server</h3>
          <div style="display:flex;gap:8px;">
            <button class="btn btn-cyan btn-sm admin-dev-only" onclick="openRenameDbModal()">✏️ Rename Active DB</button>
            <button class="btn btn-rose btn-sm admin-only" onclick="dropCurrentDb()">🗑️ Drop Active Database</button>
          </div>
        </div>
        <div id="dbCardsList" class="grid-3"></div>
      </div>
    </section>

    <!-- PAGE 1: VISUAL TABLE, COLUMN, PK & FK DESIGNER -->
    <section id="page-schema" class="page">
      <div class="page-header">
        <div>
          <h1 class="page-title" id="schemaPageTitle">Visual Table, Column, PK &amp; Foreign Key Designer</h1>
          <p class="page-sub" id="schemaPageSub">Create/rename tables, edit columns, toggle Primary Keys, and link, edit, or unlink Foreign Keys.</p>
        </div>
        <div class="admin-dev-only" style="display:flex;gap:8px;">
          <button class="btn btn-cyan" onclick="openLinkTablesModal()">🔗 Link Two Tables (Foreign Key)</button>
          <button class="btn btn-primary" onclick="openVisualTableModal()">+ Visual Create Table</button>
        </div>
      </div>

      <div class="grid-2">
        <div class="card">
          <h3 style="font-size:14px;margin-bottom:10px;">Tables in <span id="schemaDbName" style="color:var(--cyan);"></span></h3>
          <div id="schemaTableList"></div>
        </div>
        <div class="card">
          <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px;flex-wrap:wrap;gap:6px;">
            <h3 style="font-size:14px;" id="inspectTitle">Select a table to inspect</h3>
            <div id="inspectActions" class="admin-dev-only" style="display:none;gap:6px;flex-wrap:wrap;">
              <button class="btn btn-sm" onclick="openRenameTableModal()">✏️ Rename Table</button>
              <button class="btn btn-cyan btn-sm" onclick="openAlterColumnModal()">+ Add Column</button>
              <button class="btn btn-rose btn-sm" onclick="dropInspectedTable()">Drop Table</button>
            </div>
          </div>
          <div id="inspectColsWrap"></div>
          <div style="margin-top:12px;">
            <div style="font-size:11px;font-weight:700;color:var(--muted);margin-bottom:6px;">ENGINE DESCRIBE OUTPUT</div>
            <div id="inspectRaw" class="console-box" style="max-height:140px;">Select a table on the left.</div>
          </div>
        </div>
      </div>

      <!-- ACTIVE FOREIGN KEY RELATIONSHIPS MANAGER -->
      <div class="card">
        <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px;">
          <div>
            <h3 style="font-size:15px;">🔗 Active Foreign Key Relationships in <span id="fkRelDbName" style="color:var(--cyan);"></span></h3>
            <p style="font-size:12px;color:var(--muted);" id="fkRelSub">Edit or unlink any Foreign Key relationship if linked by mistake.</p>
          </div>
          <button class="btn btn-cyan btn-sm admin-dev-only" onclick="openLinkTablesModal()">+ New Foreign Key Link</button>
        </div>
        <div id="schemaRelationsWrap"></div>
      </div>
    </section>

    <!-- PAGE 2: DATA GRID BROWSER -->
    <section id="page-browser" class="page">
      <div class="page-header">
        <div>
          <h1 class="page-title" id="browserPageTitle">Data Grid Browser &amp; Visual CRUD</h1>
          <p class="page-sub" id="browserPageSub">Search, filter, insert, edit, and delete records with zero SQL required.</p>
        </div>
        <div style="display:flex;gap:8px;flex-wrap:wrap;">
          <select id="browserTableSelect" class="select" onchange="loadBrowserTable()" style="min-width:190px;font-weight:700;"></select>
          <input id="browserSearch" class="input" placeholder="🔍 Filter rows..." oninput="filterBrowserRows()">
          <button class="btn btn-emerald admin-dev-only" onclick="openInsertRowModal()">+ Insert New Row</button>
          <button class="btn btn-cyan" onclick="exportCurrentTableCsv()">⬇ Export CSV</button>
        </div>
      </div>

      <div class="card">
        <div class="table-wrap" id="browserGridWrap">
          <p style="padding:24px;color:var(--muted);">Select a table above to view its records.</p>
        </div>
      </div>
    </section>

    <!-- PAGE 3: VISUAL ERD DIAGRAM -->
    <section id="page-erd" class="page">
      <div class="page-header">
        <div>
          <h1 class="page-title">Visual Entity-Relationship Diagram (Oracle Style)</h1>
          <p class="page-sub">Drag entity cards freely. Add, edit, or unlink Foreign Key connections below.</p>
        </div>
        <div style="display:flex;gap:8px;">
          <button class="btn btn-primary admin-dev-only" onclick="openLinkTablesModal()">🔗 Link Two Tables (FK)</button>
          <button class="btn btn-cyan" onclick="autoLayoutErd()">✨ Auto-Arrange</button>
          <button class="btn" onclick="exportErdText()">📄 Save schema_erd.txt</button>
        </div>
      </div>
      <div id="erdViewport" style="margin-bottom:14px;">
        <svg id="erdLines"></svg>
        <div id="erdCardsLayer"></div>
      </div>
      <div class="card">
        <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:8px;">
          <h3 style="font-size:14px;">Connected Relationships (Edit / Delete)</h3>
          <button class="btn btn-cyan btn-sm admin-dev-only" onclick="openLinkTablesModal()">+ Add Relationship</button>
        </div>
        <div id="erdRelationsBar"></div>
      </div>
    </section>

    <!-- PAGE 4: SQL STUDIO & VISUAL JOIN BUILDER -->
    <section id="page-sql" class="page">
      <div class="page-header">
        <div>
          <h1 class="page-title" id="sqlPageTitle">SQL Query Studio &amp; Visual JOIN Builder</h1>
          <p class="page-sub" id="sqlPageSub">Use the Visual Query Builder for point-and-click queries &amp; JOINs, or write custom SQL directly.</p>
        </div>
        <div style="display:flex;gap:8px;">
          <button class="btn btn-primary" id="tabSqlBtn" onclick="switchSqlMode('editor')">💻 SQL Editor</button>
          <button class="btn" id="tabBuilderBtn" onclick="switchSqlMode('builder')">🧩 Visual Query &amp; JOIN Builder</button>
        </div>
      </div>

      <div id="sqlEditorPane" class="card">
        <div style="display:flex;gap:6px;flex-wrap:wrap;margin-bottom:10px;">
          <button class="btn btn-sm" onclick="insertSnippet('SHOW TABLES;')">SHOW TABLES</button>
          <button class="btn btn-sm" onclick="insertSnippet('SELECT * FROM departments INNER JOIN employees ON departments.dept_id = employees.dept_id;')">INNER JOIN</button>
          <button class="btn btn-sm" onclick="insertSnippet('SELECT dept_id, COUNT(*), AVG(salary) FROM employees GROUP BY dept_id;')">GROUP BY + Aggregates</button>
          <button class="btn btn-sm" onclick="insertSnippet('EXPLAIN SELECT * FROM employees WHERE emp_id = 101;')">EXPLAIN Plan</button>
          <button class="btn btn-sm admin-dev-only" onclick="insertSnippet('BEGIN;\nDELETE FROM employees WHERE emp_id = 105;\nROLLBACK;')">ACID Rollback</button>
        </div>
        <textarea id="sqlInput" class="textarea mono" rows="6" style="width:100%;color:var(--cyan);font-size:13px;" placeholder="Write SQL statements here... (Press Ctrl+Enter to execute)" onkeydown="if(event.ctrlKey && event.key==='Enter'){event.preventDefault();runSqlEditor();}">SHOW TABLES;</textarea>
        <div style="display:flex;justify-content:space-between;align-items:center;margin-top:10px;">
          <span style="font-size:12px;color:var(--muted);">Shortcut: <kbd>Ctrl + Enter</kbd> to execute</span>
          <div style="display:flex;gap:8px;">
            <button class="btn" onclick="document.getElementById('sqlOutput').textContent=''">Clear Output</button>
            <button class="btn btn-emerald" onclick="runSqlEditor()">▶ Run SQL Query</button>
          </div>
        </div>
      </div>

      <div id="sqlBuilderPane" class="card" style="display:none;">
        <div class="grid-3" style="margin-bottom:12px;">
          <div>
            <label style="font-size:11px;font-weight:700;color:var(--muted);">1. PRIMARY TABLE</label>
            <select id="qbTable1" class="select" style="width:100%;margin-top:4px;" onchange="onQbTableChange()"></select>
          </div>
          <div>
            <label style="font-size:11px;font-weight:700;color:var(--muted);">2. OPTIONAL JOIN TABLE</label>
            <select id="qbTable2" class="select" style="width:100%;margin-top:4px;" onchange="updateQbPreview()">
              <option value="">-- None (Single Table) --</option>
            </select>
          </div>
          <div>
            <label style="font-size:11px;font-weight:700;color:var(--muted);">3. JOIN TYPE</label>
            <select id="qbJoinType" class="select" style="width:100%;margin-top:4px;" onchange="updateQbPreview()">
              <option value="INNER JOIN">INNER JOIN</option>
              <option value="LEFT JOIN">LEFT JOIN</option>
            </select>
          </div>
        </div>
        <div class="grid-3" style="margin-bottom:12px;">
          <div>
            <label style="font-size:11px;font-weight:700;color:var(--muted);">FILTER COLUMN (OPTIONAL)</label>
            <select id="qbWhereCol" class="select" style="width:100%;margin-top:4px;" onchange="updateQbPreview()"></select>
          </div>
          <div>
            <label style="font-size:11px;font-weight:700;color:var(--muted);">OPERATOR &amp; VALUE</label>
            <div style="display:flex;gap:6px;margin-top:4px;">
              <select id="qbWhereOp" class="select" onchange="updateQbPreview()">
                <option value="=">=</option><option value="!=">!=</option><option value=">">&gt;</option><option value="<">&lt;</option>
              </select>
              <input id="qbWhereVal" class="input" style="flex:1;" placeholder="e.g. 10 or Active" oninput="updateQbPreview()">
            </div>
          </div>
          <div>
            <label style="font-size:11px;font-weight:700;color:var(--muted);">ORDER BY</label>
            <div style="display:flex;gap:6px;margin-top:4px;">
              <select id="qbOrderCol" class="select" style="flex:1;" onchange="updateQbPreview()"></select>
              <select id="qbOrderDir" class="select" onchange="updateQbPreview()"><option>ASC</option><option>DESC</option></select>
            </div>
          </div>
        </div>
        <div style="background:var(--bg-input);border:1px solid var(--border);border-radius:8px;padding:10px 12px;margin-bottom:12px;display:flex;justify-content:space-between;align-items:center;gap:10px;">
          <code id="qbGeneratedSql" class="mono" style="color:var(--cyan);font-size:13px;">SELECT * FROM ...</code>
          <button class="btn btn-emerald" onclick="runVisualBuilderQuery()">▶ Run Built Query</button>
        </div>
      </div>

      <div class="card">
        <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px;">
          <h3 style="font-size:14px;">Execution Result</h3>
          <span id="sqlMeta" style="font-size:12px;color:var(--muted);">Ready</span>
        </div>
        <div id="sqlOutput" class="console-box">Execute a query above to see results here.</div>
      </div>
    </section>

    <!-- PAGE 5: ENTERPRISE ENGINE -->
    <section id="page-enterprise" class="page">
      <div class="page-header">
        <div>
          <h1 class="page-title">Enterprise Engine: Indexes, EXPLAIN, ACID &amp; Automation</h1>
          <p class="page-sub">Create or drop indexes, test atomic rollbacks, and manage Views, Triggers &amp; CSV data.</p>
        </div>
      </div>

      <div class="grid-2">
        <div class="card">
          <h3 style="font-size:15px;margin-bottom:6px;">⚡ B-Tree / Hash Index &amp; EXPLAIN Query Planner</h3>
          <p style="font-size:12px;color:var(--muted);margin-bottom:12px;">Create or drop an index and compare O(1) INDEX SCAN vs O(N) FULL TABLE SCAN.</p>
          <div style="display:flex;gap:8px;margin-bottom:10px;">
            <select id="idxTable" class="select" style="flex:1;" onchange="populateIdxCols()"></select>
            <select id="idxCol" class="select" style="flex:1;"></select>
            <button class="btn btn-primary" onclick="createIndexUi()">+ Create Index</button>
          </div>
          <div id="activeIndexesList" style="margin-bottom:10px;display:flex;flex-wrap:wrap;gap:6px;"></div>
          <div style="display:flex;gap:8px;margin-bottom:10px;">
            <input id="explainQueryInput" class="input mono" style="flex:1;" value="SELECT * FROM employees WHERE emp_id = 101">
            <button class="btn btn-cyan" onclick="runExplainUi()">🔍 EXPLAIN Plan</button>
          </div>
          <div id="explainOut" class="console-box" style="max-height:140px;">Run EXPLAIN to inspect query execution strategy.</div>
        </div>

        <div class="card">
          <h3 style="font-size:15px;margin-bottom:6px;">🛡️ Interactive ACID Transaction Sandbox</h3>
          <p style="font-size:12px;color:var(--muted);margin-bottom:12px;">Queue DML changes inside a transaction block, then COMMIT permanently or ROLLBACK atomically.</p>
          <div style="display:flex;gap:8px;margin-bottom:10px;">
            <input id="acidCmdInput" class="input mono" style="flex:1;" value="DELETE FROM employees WHERE emp_id = 105">
            <button class="btn" onclick="queueAcidStmt()">+ Queue DML</button>
          </div>
          <div id="acidQueueBox" class="console-box" style="max-height:110px;margin-bottom:10px;color:var(--amber);">BEGIN;\n-- Queue DML statements above, then Commit or Rollback</div>
          <div style="display:flex;gap:8px;">
            <button class="btn btn-emerald" style="flex:1;justify-content:center;" onclick="execAcid('COMMIT')">✔ COMMIT Transaction</button>
            <button class="btn btn-rose" style="flex:1;justify-content:center;" onclick="execAcid('ROLLBACK')">↩ ROLLBACK Transaction</button>
            <button class="btn" onclick="resetAcidQueue()">Clear</button>
          </div>
        </div>

        <div class="card">
          <h3 style="font-size:15px;margin-bottom:10px;">👁️ Virtual Views &amp; Automated Triggers</h3>
          <div style="display:flex;gap:8px;margin-bottom:8px;">
            <input id="viewName" class="input" style="width:140px;" placeholder="view_name">
            <input id="viewSql" class="input mono" style="flex:1;" placeholder="SELECT full_name, salary FROM employees">
            <button class="btn btn-primary btn-sm" onclick="createViewUi()">+ View</button>
          </div>
          <div style="display:flex;gap:8px;margin-bottom:10px;">
            <input id="trigSql" class="input mono" style="flex:1;" placeholder="CREATE TRIGGER trg_audit AFTER INSERT ON employees ...">
            <button class="btn btn-amber btn-sm" onclick="createTriggerUi()">+ Trigger</button>
          </div>
          <div id="viewsTriggersList" style="margin-bottom:8px;"></div>
          <div id="vtOut" class="console-box" style="max-height:110px;">Views and triggers status will appear here.</div>
        </div>

        <div class="card">
          <h3 style="font-size:15px;margin-bottom:10px;">📂 CSV Data Import &amp; Export</h3>
          <p style="font-size:12px;color:var(--muted);margin-bottom:10px;">Import CSV rows directly into any table in the active database (with FK &amp; Undo validation).</p>
          <div style="display:flex;gap:8px;margin-bottom:8px;">
            <select id="csvTargetTable" class="select" style="flex:1;"></select>
            <input type="file" id="csvFileInput" accept=".csv,.txt" class="input" style="flex:1;padding:6px;">
          </div>
          <button class="btn btn-emerald" style="width:100%;justify-content:center;" onclick="importCsvUi()">⬆ Import CSV Rows into Table</button>
          <div id="csvOut" class="console-box" style="max-height:110px;margin-top:10px;">Select a target table and CSV file.</div>
        </div>
      </div>
    </section>

    <!-- PAGE 6: SECURITY, WAL, BACKUPS & QA -->
    <section id="page-security" class="page">
      <div class="page-header">
        <div>
          <h1 class="page-title">RBAC Security, Audit WAL, Backups &amp; Automated QA</h1>
          <p class="page-sub">Create, edit, or delete RBAC accounts, inspect Write-Ahead Logs, manage SHA-256 backups, and run QA tests.</p>
        </div>
        <button class="btn btn-emerald" onclick="runFullQaSuite()">🧪 Run All 26 Engine Tests + GUI QA</button>
      </div>

      <div class="grid-2">
        <div class="card">
          <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px;">
            <h3 style="font-size:15px;">🔐 RBAC Users &amp; SHA-256 Roles</h3>
            <button class="btn btn-primary btn-sm admin-only" onclick="openUserModal()">+ Create User</button>
          </div>
          <div id="usersTableWrap" class="table-wrap"></div>
        </div>

        <div class="card">
          <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px;">
            <h3 style="font-size:15px;">💾 Snapshots &amp; SHA-256 Disaster Recovery</h3>
            <button class="btn btn-emerald btn-sm" onclick="createBackupUi()">+ Create Backup Snapshot</button>
          </div>
          <div id="backupsList" style="max-height:220px;overflow-y:auto;"></div>
        </div>
      </div>

      <div class="grid-2">
        <div class="card">
          <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px;">
            <h3 style="font-size:15px;">📜 Write-Ahead Audit Log (audit.wal)</h3>
            <button class="btn btn-sm" onclick="loadWalLog()">🔄 Refresh WAL</button>
          </div>
          <div id="walBox" class="console-box" style="max-height:240px;">No WAL entries yet.</div>
        </div>

        <div class="card">
          <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px;">
            <h3 style="font-size:15px;">✅ Automated Verification &amp; Test Suite</h3>
            <span id="qaBadge" class="badge badge-admin">READY</span>
          </div>
          <div id="qaBox" class="console-box" style="max-height:240px;">Click "Run All 26 Engine Tests + GUI QA" above to verify every engine module.</div>
        </div>
      </div>
    </section>

  </main>
</div>

<footer class="statusbar">
  <span id="statusMsg">Ready — BashQL Studio v3.3 Connected to Native Engine</span>
  <span style="color:var(--muted);">Role-Based Dashboards • Strict FK Integrity • Undo/Redo (Ctrl+Z)</span>
</footer>

<div id="modalBackdrop" class="modal-backdrop" onclick="if(event.target===this)closeModal()">
  <div class="modal-box" id="modalContent"></div>
</div>

<script>
let STATE = {
  user: null,
  role: null,
  activeDb: null,
  databases: [],
  schema: { tables: {}, relations: [], indexes: [], views: [], triggers: [] },
  browserCols: [],
  browserRows: [],
  filteredRows: [],
  erdPositions: {},
  acidQueue: []
};

let _alertTimer = null;
function showFloatingAlert(msg, isErr = true, title = null) {
  const box = document.getElementById('floatingAlert');
  const icon = document.getElementById('floatingAlertIcon');
  const ttl = document.getElementById('floatingAlertTitle');
  const txt = document.getElementById('floatingAlertText');
  box.className = 'show ' + (isErr ? 'err' : 'ok');
  icon.textContent = isErr ? '🚫' : '✅';
  ttl.textContent = title || (isErr ? 'Validation / Permission Alert' : 'Success');
  txt.textContent = msg;
  if (_alertTimer) clearTimeout(_alertTimer);
  _alertTimer = setTimeout(() => { box.classList.remove('show'); }, isErr ? 6500 : 3500);
}
function hideFloatingAlert() {
  document.getElementById('floatingAlert').classList.remove('show');
}

function showModalAlert(msg) {
  const el = document.getElementById('modalAlertBox');
  if (el) {
    el.textContent = '⚠️ ' + msg;
    el.classList.add('show');
  }
  showFloatingAlert(msg, true);
}

function toast(msg, isErr = false) {
  const el = document.getElementById('statusMsg');
  el.textContent = (isErr ? '⚠ ' : '✔ ') + msg;
  el.style.color = isErr ? 'var(--rose)' : 'var(--emerald)';
  if (isErr) {
    showFloatingAlert(msg, true);
  }
}

async function api(path, body = null) {
  const opts = body ? {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ ...body, _user: STATE.user, _role: STATE.role, _db: STATE.activeDb })
  } : { method: 'GET' };
  const res = await fetch(path, opts);
  return await res.json();
}

// Global Ctrl+Z / Ctrl+Y shortcut when not typing in inputs
document.addEventListener('keydown', (e) => {
  if (STATE.role === 'GUEST') return;
  const tag = (document.activeElement?.tagName || '').toUpperCase();
  if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') return;
  if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'z' && !e.shiftKey) {
    e.preventDefault();
    triggerUndo();
  } else if ((e.ctrlKey || e.metaKey) && (e.key.toLowerCase() === 'y' || (e.shiftKey && e.key.toLowerCase() === 'z'))) {
    e.preventDefault();
    triggerRedo();
  }
});

function updateUndoRedoUi(u) {
  if (!u) return;
  const ub = document.getElementById('undoBtn');
  const rb = document.getElementById('redoBtn');
  ub.disabled = !u.can_undo;
  ub.textContent = `↩ Undo (${u.undo_count || 0})`;
  ub.title = u.can_undo ? `Undo: ${u.last_undo} (Ctrl+Z)` : 'Nothing to undo';

  rb.disabled = !u.can_redo;
  rb.textContent = `↪ Redo (${u.redo_count || 0})`;
  rb.title = u.can_redo ? `Redo: ${u.last_redo} (Ctrl+Y)` : 'Nothing to redo';
}

async function triggerUndo() {
  const r = await api('/api/undo', {});
  if (r.ok) {
    if (r.db) STATE.activeDb = r.db;
    await refreshWorkspace();
    const activePage = document.querySelector('.page.active')?.id?.replace('page-', '');
    if (activePage) nav(activePage);
    toast(`Undid: ${r.label}`);
    showFloatingAlert(`Reverted: ${r.label}`, false, 'Undo Completed');
  } else {
    toast(r.error || 'Nothing to undo.', true);
  }
}

async function triggerRedo() {
  const r = await api('/api/redo', {});
  if (r.ok) {
    if (r.db) STATE.activeDb = r.db;
    await refreshWorkspace();
    const activePage = document.querySelector('.page.active')?.id?.replace('page-', '');
    if (activePage) nav(activePage);
    toast(`Redid: ${r.label}`);
    showFloatingAlert(`Re-applied: ${r.label}`, false, 'Redo Completed');
  } else {
    toast(r.error || 'Nothing to redo.', true);
  }
}

/* ==================== ROLE-BASED DASHBOARD & VISIBILITY ENGINE ==================== */
function applyRolePermissions() {
  const isGuest = STATE.role === 'GUEST';
  const isAdmin = STATE.role === 'ADMIN';

  // Hide elements restricted to ADMIN / DEVELOPER when GUEST
  document.querySelectorAll('.admin-dev-only').forEach(el => {
    el.style.display = isGuest ? 'none' : '';
  });
  // Hide elements strictly restricted to ADMIN
  document.querySelectorAll('.admin-only').forEach(el => {
    el.style.display = isAdmin ? '' : 'none';
  });

  // Role-specific banners on Home Dashboard
  document.getElementById('guestRoleBanner').style.display = isGuest ? 'block' : 'none';
  document.getElementById('devRoleBanner').style.display = (STATE.role === 'DEVELOPER') ? 'block' : 'none';

  // Tailor Labels & Quick Actions per Role
  const qaGrid = document.getElementById('quickActionsGrid');
  if (isGuest) {
    document.getElementById('homeWelcomeTitle').textContent = `Welcome, ${STATE.user} — Guest Read-Only Portal`;
    document.getElementById('homeWelcomeSub').textContent = 'Explore database schemas, inspect Visual ERDs, filter & export table records, and run SELECT queries.';
    document.getElementById('navToolsLbl').textContent = 'Read-Only Explorer';
    document.getElementById('navSchemaBtn').textContent = '📐 Schema & PK/FK Viewer';
    document.getElementById('navBrowserBtn').textContent = '📊 Data Browser & CSV Export';
    document.getElementById('navSqlBtn').textContent = '💻 Read-Only SQL & JOINs';
    document.getElementById('schemaPageTitle').textContent = 'Schema & Relationship Viewer (Read-Only)';
    document.getElementById('schemaPageSub').textContent = 'Inspect table definitions, data types, Primary Keys, and Foreign Key links.';
    document.getElementById('fkRelSub').textContent = 'Active Foreign Key relationships in this database.';
    document.getElementById('browserPageTitle').textContent = 'Data Browser & CSV Export (Read-Only)';
    document.getElementById('browserPageSub').textContent = 'Search, filter, and export table records to CSV.';
    document.getElementById('sqlPageTitle').textContent = 'Read-Only SQL & Visual JOIN Query Builder';
    document.getElementById('sqlPageSub').textContent = 'Execute SELECT, SHOW, DESCRIBE, and EXPLAIN queries.';
    document.getElementById('quickActionsHeading').textContent = 'Available Read-Only Tools for Your Role';

    qaGrid.innerHTML = `
      <button class="action-tile" onclick="nav('schema')">
        <div style="font-size:18px;margin-bottom:6px;">📐 <strong>Inspect Table Schemas &amp; Keys</strong></div>
        <div style="font-size:12px;color:var(--muted);">View table columns, data types, Primary Keys, and Foreign Key links.</div>
      </button>
      <button class="action-tile" onclick="nav('browser')">
        <div style="font-size:18px;margin-bottom:6px;">📊 <strong>Browse Records &amp; Export CSV</strong></div>
        <div style="font-size:12px;color:var(--muted);">Search, filter, and download table datasets as CSV files.</div>
      </button>
      <button class="action-tile" onclick="nav('erd')">
        <div style="font-size:18px;margin-bottom:6px;">🗺️ <strong>Interactive Visual ERD</strong></div>
        <div style="font-size:12px;color:var(--muted);">Explore entity relationships visually and export schema_erd.txt.</div>
      </button>
      <button class="action-tile" onclick="nav('sql')">
        <div style="font-size:18px;margin-bottom:6px;">💻 <strong>Run SELECT &amp; JOIN Queries</strong></div>
        <div style="font-size:12px;color:var(--muted);">Build multi-table JOIN queries or inspect query plans with EXPLAIN.</div>
      </button>
    `;
  } else {
    document.getElementById('homeWelcomeTitle').textContent = `Welcome, ${STATE.user} — BashQL Studio`;
    document.getElementById('homeWelcomeSub').textContent = 'Every action across all modules supports Edit, Delete, and instant multi-step Undo/Redo.';
    document.getElementById('navToolsLbl').textContent = 'No-Code Visual Tools';
    document.getElementById('navSchemaBtn').textContent = '📐 Visual Table, PK & FK';
    document.getElementById('navBrowserBtn').textContent = '📊 Data Grid & CRUD';
    document.getElementById('navSqlBtn').textContent = '💻 SQL Studio & JOIN Builder';
    document.getElementById('schemaPageTitle').textContent = 'Visual Table, Column, PK & Foreign Key Designer';
    document.getElementById('schemaPageSub').textContent = 'Create/rename tables, edit columns, toggle Primary Keys, and link, edit, or unlink Foreign Keys.';
    document.getElementById('fkRelSub').textContent = 'Edit or unlink any Foreign Key relationship if linked by mistake.';
    document.getElementById('browserPageTitle').textContent = 'Data Grid Browser & Visual CRUD';
    document.getElementById('browserPageSub').textContent = 'Search, filter, insert, edit, and delete records with zero SQL required.';
    document.getElementById('sqlPageTitle').textContent = 'SQL Query Studio & Visual JOIN Builder';
    document.getElementById('sqlPageSub').textContent = 'Use the Visual Query Builder for point-and-click queries & JOINs, or write custom SQL directly.';
    document.getElementById('quickActionsHeading').textContent = 'Quick Actions — Choose How You Want to Work';

    qaGrid.innerHTML = `
      <button class="action-tile" onclick="nav('schema')">
        <div style="font-size:18px;margin-bottom:6px;">📐 <strong>Design, Link &amp; Unlink PK/FK</strong></div>
        <div style="font-size:12px;color:var(--muted);">Create/rename tables, edit columns, set/remove PKs, and link, edit, or unlink Foreign Keys visually.</div>
      </button>
      <button class="action-tile" onclick="nav('browser')">
        <div style="font-size:18px;margin-bottom:6px;">📊 <strong>Browse, Add &amp; Edit Rows</strong></div>
        <div style="font-size:12px;color:var(--muted);">Search records and insert, update, or delete rows with auto-generated forms and full Undo support.</div>
      </button>
      <button class="action-tile" onclick="nav('erd')">
        <div style="font-size:18px;margin-bottom:6px;">🗺️ <strong>Interactive Visual ERD</strong></div>
        <div style="font-size:12px;color:var(--muted);">Drag entity cards, inspect PK/FK links, and add, edit, or unlink relationships directly.</div>
      </button>
      <button class="action-tile" onclick="nav('sql')">
        <div style="font-size:18px;margin-bottom:6px;">💻 <strong>SQL Studio &amp; Visual JOINs</strong></div>
        <div style="font-size:12px;color:var(--muted);">Build multi-table JOIN queries visually or run raw multi-line SQL scripts with instant tabular results.</div>
      </button>
      <button class="action-tile" onclick="nav('enterprise')">
        <div style="font-size:18px;margin-bottom:6px;">🚀 <strong>Indexes, EXPLAIN &amp; ACID</strong></div>
        <div style="font-size:12px;color:var(--muted);">Create/drop indexes, benchmark O(1) Index Scans, manage Views &amp; Triggers, and test ACID rollbacks.</div>
      </button>
      <button class="action-tile" onclick="nav('security')">
        <div style="font-size:18px;margin-bottom:6px;">🛡️ <strong>RBAC, Backups &amp; QA Suite</strong></div>
        <div style="font-size:12px;color:var(--muted);">Inspect the Write-Ahead Audit Log, manage .tar.gz backups, run QA tests, and manage RBAC roles.</div>
      </button>
    `;
  }
}

function toggleLoginPw() {
  const inp = document.getElementById('loginPass');
  const eye = document.getElementById('pwEye');
  inp.type = inp.type === 'password' ? 'text' : 'password';
  eye.textContent = inp.type === 'password' ? 'Show' : 'Hide';
}

function quickLogin(u, p) {
  document.getElementById('loginUser').value = u;
  document.getElementById('loginPass').value = p;
  submitLogin();
}

async function submitLogin() {
  const username = document.getElementById('loginUser').value.trim();
  const password = document.getElementById('loginPass').value;
  document.getElementById('loginErr').textContent = '';
  try {
    const r = await api('/api/login', { username, password });
    if (r.ok) {
      STATE.user = r.user;
      STATE.role = r.role;
      document.getElementById('loginScreen').style.display = 'none';
      const badge = document.getElementById('userBadge');
      badge.textContent = `${r.user} • ${r.role}`;
      badge.className = 'badge ' + (r.role === 'ADMIN' ? 'badge-admin' : (r.role === 'DEVELOPER' ? 'badge-dev' : 'badge-guest'));
      document.getElementById('statRole').textContent = r.role;
      applyRolePermissions();
      nav('home');
      await refreshWorkspace();
      toast(`Authenticated as ${r.user} (${r.role})`);
    } else {
      document.getElementById('loginErr').textContent = r.error || 'Invalid credentials.';
    }
  } catch (e) {
    document.getElementById('loginErr').textContent = 'Server connection error: ' + e.message;
  }
}

function logout() {
  STATE.user = null;
  STATE.role = null;
  hideFloatingAlert();
  document.getElementById('loginPass').value = '';
  document.getElementById('loginErr').textContent = '';
  document.getElementById('loginScreen').style.display = 'flex';
}

async function shutdownApp() {
  toast('Shutting down BashQL Studio server...');
  try { await api('/api/shutdown', {}); } catch (e) {}
  document.body.innerHTML = '<div style="display:flex;height:100vh;align-items:center;justify-content:center;flex-direction:column;gap:12px;color:#94a3b8;"><h2>BashQL Studio Closed</h2><p>You can safely close this window now.</p></div>';
  window.close();
}

function toggleFullscreen() {
  if (!document.fullscreenElement) document.documentElement.requestFullscreen().catch(() => {});
  else document.exitFullscreen().catch(() => {});
}

async function refreshWorkspace() {
  const info = await api('/api/state?db=' + encodeURIComponent(STATE.activeDb || ''));
  STATE.databases = info.databases || [];
  updateUndoRedoUi(info.undo);

  if (!STATE.activeDb || !STATE.databases.some(d => d.name === STATE.activeDb)) {
    STATE.activeDb = STATE.databases.length ? STATE.databases[0].name : null;
  }
  const sel = document.getElementById('dbSelect');
  sel.innerHTML = STATE.databases.length
    ? STATE.databases.map(d => `<option value="${d.name}" ${d.name === STATE.activeDb ? 'selected' : ''}>${d.name} (${d.table_count} tbls)</option>`).join('')
    : '<option value="">(No Databases)</option>';

  if (STATE.activeDb) {
    const sc = await api('/api/schema?db=' + encodeURIComponent(STATE.activeDb));
    STATE.schema = sc;
  } else {
    STATE.schema = { tables: {}, relations: [], indexes: [], views: [], triggers: [] };
  }

  const curDbObj = STATE.databases.find(d => d.name === STATE.activeDb);
  document.getElementById('statDbs').textContent = STATE.databases.length;
  document.getElementById('statTbls').textContent = curDbObj ? curDbObj.table_count : 0;
  document.getElementById('statRows').textContent = curDbObj ? curDbObj.row_count : 0;
  document.getElementById('sidebarStats').innerHTML = `
    <div><strong>Active DB:</strong> <span style="color:var(--cyan)">${STATE.activeDb || 'None'}</span></div>
    <div><strong>Tables:</strong> ${curDbObj ? curDbObj.table_count : 0} | <strong>Rows:</strong> ${curDbObj ? curDbObj.row_count : 0}</div>
    <div><strong>Role:</strong> ${STATE.role}</div>
  `;

  renderHomeDbCards();
  renderSchemaPage();
  populateTableDropdowns();
  applyRolePermissions();
}

async function switchDb(dbName) {
  STATE.activeDb = dbName;
  STATE.erdPositions = {};
  await refreshWorkspace();
  const activePage = document.querySelector('.page.active')?.id?.replace('page-', '');
  if (activePage) nav(activePage);
  toast(`Switched to database '${dbName}'`);
}

function nav(pageKey) {
  if (STATE.role === 'GUEST' && (pageKey === 'enterprise' || pageKey === 'security')) {
    showFloatingAlert('Access Restricted: GUEST accounts cannot access Enterprise Administration.', true, 'Access Denied');
    return;
  }
  document.querySelectorAll('.nav-item').forEach(b => b.classList.toggle('active', b.dataset.page === pageKey));
  document.querySelectorAll('.page').forEach(p => p.classList.remove('active'));
  const target = document.getElementById('page-' + pageKey);
  if (target) target.classList.add('active');

  if (pageKey === 'schema') renderSchemaPage();
  else if (pageKey === 'browser') loadBrowserTable();
  else if (pageKey === 'erd') renderErd();
  else if (pageKey === 'sql') { populateTableDropdowns(); onQbTableChange(); }
  else if (pageKey === 'enterprise') { populateTableDropdowns(); populateIdxCols(); renderIndexesList(); renderViewsTriggersList(); }
  else if (pageKey === 'security') { loadUsers(); loadBackups(); loadWalLog(); }
}

function renderHomeDbCards() {
  const wrap = document.getElementById('dbCardsList');
  if (!STATE.databases.length) {
    wrap.innerHTML = STATE.role === 'GUEST'
      ? '<p style="color:var(--muted);font-size:13px;">No databases exist on the server yet. Ask an ADMIN or DEVELOPER to create one.</p>'
      : '<p style="color:var(--muted);font-size:13px;">No databases yet. Click "+ Create Blank Database" or "1-Click Sample Database".</p>';
    return;
  }
  wrap.innerHTML = STATE.databases.map(d => `
    <div class="action-tile" onclick="switchDb('${d.name}')" style="${d.name === STATE.activeDb ? 'border-color:var(--cyan);' : ''}">
      <div style="display:flex;justify-content:space-between;align-items:center;">
        <strong style="font-size:15px;color:var(--cyan);">🗄️ ${d.name}</strong>
        ${d.name === STATE.activeDb ? '<span class="badge badge-admin">ACTIVE</span>' : ''}
      </div>
      <div style="font-size:12px;color:var(--muted);margin-top:6px;">
        ${d.table_count} Tables • ${d.row_count} Total Records
      </div>
      <div style="font-size:11px;color:var(--muted);margin-top:4px;">
        ${d.tables.length ? d.tables.join(', ') : 'Empty database'}
      </div>
    </div>
  `).join('');
}

async function loadDemoDb() {
  toast('Creating Company_Demo sample database...');
  const r = await api('/api/demo', {});
  if (!r.ok) return toast(r.error || 'Failed to load Demo DB', true);
  STATE.activeDb = r.db;
  STATE.erdPositions = {};
  await refreshWorkspace();
  toast('Loaded Company_Demo with departments, employees & projects!');
  showFloatingAlert('Company_Demo loaded with 3 tables (departments, employees, projects) & Foreign Keys!', false, 'Sample Database Ready');
}

/* ==================== MODAL SYSTEM ==================== */
function openModal(html) {
  document.getElementById('modalContent').innerHTML = html;
  document.getElementById('modalBackdrop').classList.add('open');
}
function closeModal() {
  document.getElementById('modalBackdrop').classList.remove('open');
}

function openNewDbModal() {
  openModal(`
    <h3 style="margin-bottom:8px;">Create New Database</h3>
    <p style="font-size:12px;color:var(--muted);margin-bottom:12px;">Use letters, numbers, and underscores only.</p>
    <div id="modalAlertBox" class="modal-alert"></div>
    <input id="newDbInput" class="input" style="width:100%;margin-bottom:14px;" placeholder="e.g. Hospital_DB" onkeydown="if(event.key==='Enter')submitNewDb()">
    <div style="display:flex;justify-content:flex-end;gap:8px;">
      <button class="btn" onclick="closeModal()">Cancel</button>
      <button class="btn btn-primary" onclick="submitNewDb()">Create Database</button>
    </div>
  `);
  setTimeout(() => document.getElementById('newDbInput').focus(), 40);
}

async function submitNewDb() {
  const name = document.getElementById('newDbInput').value.trim();
  if (!name) return showModalAlert('Please enter a database name.');
  const r = await api('/api/db/create', { name });
  if (r.ok) {
    STATE.activeDb = name;
    closeModal();
    await refreshWorkspace();
    toast(`Database '${name}' created.`);
  } else {
    showModalAlert(r.error || 'Failed to create database');
  }
}

function openRenameDbModal() {
  if (!STATE.activeDb) return toast('No active database selected.', true);
  openModal(`
    <h3 style="margin-bottom:8px;">✏️ Rename Database '${STATE.activeDb}'</h3>
    <div id="modalAlertBox" class="modal-alert"></div>
    <input id="renameDbInput" class="input" style="width:100%;margin-bottom:14px;" value="${STATE.activeDb}" onkeydown="if(event.key==='Enter')submitRenameDb()">
    <div style="display:flex;justify-content:flex-end;gap:8px;">
      <button class="btn" onclick="closeModal()">Cancel</button>
      <button class="btn btn-emerald" onclick="submitRenameDb()">Save New Name</button>
    </div>
  `);
  setTimeout(() => document.getElementById('renameDbInput').focus(), 40);
}

async function submitRenameDb() {
  const new_name = document.getElementById('renameDbInput').value.trim();
  if (!new_name || new_name === STATE.activeDb) return closeModal();
  const r = await api('/api/db/rename', { old_name: STATE.activeDb, new_name });
  if (r.ok) {
    STATE.activeDb = new_name;
    closeModal();
    await refreshWorkspace();
    toast(`Renamed database to '${new_name}'.`);
  } else {
    showModalAlert(r.error || 'Failed to rename database');
  }
}

async function dropCurrentDb() {
  if (!STATE.activeDb) return;
  if (!confirm(`Drop database '${STATE.activeDb}' and all its tables permanently? (Can be undone with Ctrl+Z)`)) return;
  const r = await api('/api/db/drop', { name: STATE.activeDb });
  if (r.ok) {
    STATE.activeDb = null;
    await refreshWorkspace();
    toast('Database dropped (click Undo to restore if needed).');
  } else {
    toast(r.error || 'Error dropping database', true);
  }
}

function openHelpModal() {
  openModal(`
    <h3 style="color:var(--cyan);margin-bottom:10px;">📘 Quick Guide &amp; Safety Features</h3>
    <div style="font-size:13px;color:var(--txt);line-height:1.65;display:flex;flex-direction:column;gap:10px;">
      <div><strong>1. Role-Based Dashboards (ADMIN / DEVELOPER / GUEST):</strong> Each role sees only the modules and actions permitted for its privilege level.</div>
      <div><strong>2. Strict Referential Integrity &amp; Key Guards:</strong> Foreign Keys are validated on every <code>INSERT</code>, <code>UPDATE</code>, <code>DELETE</code>, and CSV import. Referenced Primary Keys cannot be dropped until unlinked.</div>
      <div><strong>3. Global Undo &amp; Redo (Ctrl+Z / Ctrl+Y):</strong> Revert any schema change, data edit, or user modification immediately.</div>
      <div><strong>4. Default Credentials:</strong> Both <code>Ahmed</code> (ADMIN) and <code>guest</code> (GUEST) use password <code>ahmed</code>.</div>
    </div>
    <div style="text-align:right;margin-top:16px;">
      <button class="btn btn-primary" onclick="closeModal()">Got It!</button>
    </div>
  `);
}

/* ==================== SCHEMA, COLUMN, PK & FK EDITOR ==================== */
let selectedSchemaTable = null;

function renderSchemaPage() {
  document.getElementById('schemaDbName').textContent = STATE.activeDb || '(None)';
  const fkDbEl = document.getElementById('fkRelDbName');
  if (fkDbEl) fkDbEl.textContent = STATE.activeDb || '(None)';

  const tblNames = Object.keys(STATE.schema.tables || {});
  const listEl = document.getElementById('schemaTableList');
  if (!tblNames.length) {
    listEl.innerHTML = '<p style="color:var(--muted);font-size:13px;">No tables in this database.</p>';
    document.getElementById('inspectTitle').textContent = 'No tables available';
    document.getElementById('inspectActions').style.display = 'none';
    document.getElementById('inspectColsWrap').innerHTML = '';
    document.getElementById('inspectRaw').textContent = '';
  } else {
    if (!selectedSchemaTable || !tblNames.includes(selectedSchemaTable)) {
      selectedSchemaTable = tblNames[0];
    }
    listEl.innerHTML = tblNames.map(t => {
      const info = STATE.schema.tables[t];
      const active = t === selectedSchemaTable;
      return `
        <div onclick="inspectTable('${t}')" style="padding:11px 14px;border-radius:9px;margin-bottom:6px;cursor:pointer;display:flex;justify-content:space-between;align-items:center;background:${active ? 'var(--accent)' : 'var(--bg-card)'};">
          <strong>📋 ${t}</strong>
          <span style="font-size:12px;opacity:0.85;">${info.columns.length} cols • ${info.row_count} rows</span>
        </div>
      `;
    }).join('');
    inspectTable(selectedSchemaTable);
  }
  renderSchemaRelationsTable();
}

function renderSchemaRelationsTable() {
  const wrap = document.getElementById('schemaRelationsWrap');
  if (!wrap) return;
  const rels = STATE.schema.relations || [];
  const isGuest = STATE.role === 'GUEST';
  if (!rels.length) {
    wrap.innerHTML = '<p style="color:var(--muted);font-size:13px;">No Foreign Key relationships defined yet.</p>';
    return;
  }
  wrap.innerHTML = `
    <div class="table-wrap">
      <table>
        <thead>
          <tr>
            <th>Child Table (FK ∞)</th>
            <th>Child Column</th>
            <th>Parent Table (PK 1)</th>
            <th>Parent Column</th>
            ${isGuest ? '' : '<th style="text-align:right;">Actions</th>'}
          </tr>
        </thead>
        <tbody>
          ${rels.map(r => `
            <tr>
              <td class="mono"><strong>${r.from_table}</strong></td>
              <td class="mono" style="color:var(--cyan);">${r.from_col}</td>
              <td class="mono"><strong>${r.to_table}</strong></td>
              <td class="mono" style="color:var(--amber);">${r.to_col}</td>
              ${isGuest ? '' : `
                <td style="text-align:right;white-space:nowrap;">
                  <button class="btn btn-cyan btn-sm" onclick="openEditFkModal('${r.from_table}','${r.from_col}','${r.to_table}','${r.to_col}')">✏️ Edit FK</button>
                  <button class="btn btn-rose btn-sm" onclick="unlinkFkUi('${r.from_table}','${r.from_col}')">🔓 Unlink FK</button>
                </td>
              `}
            </tr>
          `).join('')}
        </tbody>
      </table>
    </div>
  `;
}

async function inspectTable(t) {
  selectedSchemaTable = t;
  const isGuest = STATE.role === 'GUEST';
  document.querySelectorAll('#schemaTableList > div').forEach(el => {
    el.style.background = el.textContent.includes('📋 ' + t) ? 'var(--accent)' : 'var(--bg-card)';
  });
  document.getElementById('inspectTitle').textContent = `Schema: ${t}`;
  document.getElementById('inspectActions').style.display = isGuest ? 'none' : 'flex';
  const info = STATE.schema.tables[t];
  if (info) {
    document.getElementById('inspectColsWrap').innerHTML = `
      <div class="table-wrap">
        <table>
          <thead>
            <tr>
              <th>Column</th>
              <th>Type</th>
              <th>Constraints</th>
              ${isGuest ? '' : '<th style="text-align:right;">Column / PK / FK Actions</th>'}
            </tr>
          </thead>
          <tbody>
            ${info.columns.map(c => `
              <tr>
                <td class="mono"><strong>${c.name}</strong></td>
                <td class="mono" style="color:var(--cyan);">${c.type}</td>
                <td>
                  ${c.pk ? '<span class="badge badge-pk">🔑 PK</span> ' : ''}
                  ${c.fk ? `<span class="badge badge-fk">🔗 FK → ${c.target || ''}</span> ` : ''}
                  ${c.not_null && !c.pk ? '<span class="badge" style="background:rgba(148,163,184,0.2);">NOT NULL</span> ' : ''}
                  ${c.unique && !c.pk ? '<span class="badge" style="background:rgba(168,85,247,0.2);color:var(--purple);">UNIQUE</span>' : ''}
                </td>
                ${isGuest ? '' : `
                  <td style="text-align:right;white-space:nowrap;">
                    <button class="btn btn-cyan btn-sm" onclick="openEditColumnModal('${t}', '${c.name}')">✏️ Edit / PK</button>
                    ${c.fk ? `<button class="btn btn-amber btn-sm" onclick="unlinkFkUi('${t}', '${c.name}')">🔓 Unlink FK</button>` : ''}
                    <button class="btn btn-rose btn-sm" onclick="dropColumnUi('${t}', '${c.name}')">Drop</button>
                  </td>
                `}
              </tr>
            `).join('')}
          </tbody>
        </table>
      </div>
    `;
  }
  const r = await api('/api/sql', { sql: `DESCRIBE ${t}` });
  document.getElementById('inspectRaw').textContent = r.output || '';
}

function openRenameTableModal() {
  if (!selectedSchemaTable) return;
  openModal(`
    <h3 style="margin-bottom:8px;">✏️ Rename Table '${selectedSchemaTable}'</h3>
    <div id="modalAlertBox" class="modal-alert"></div>
    <input id="renameTblInput" class="input mono" style="width:100%;margin-bottom:14px;" value="${selectedSchemaTable}" onkeydown="if(event.key==='Enter')submitRenameTable()">
    <div style="display:flex;justify-content:flex-end;gap:8px;">
      <button class="btn" onclick="closeModal()">Cancel</button>
      <button class="btn btn-emerald" onclick="submitRenameTable()">Save Table Name</button>
    </div>
  `);
}

async function submitRenameTable() {
  const new_table = document.getElementById('renameTblInput').value.trim();
  if (!new_table || new_table === selectedSchemaTable) return closeModal();
  const r = await api('/api/schema/rename-table', { old_table: selectedSchemaTable, new_table });
  if (r.ok) {
    selectedSchemaTable = new_table;
    closeModal();
    await refreshWorkspace();
    toast(r.message);
  } else {
    showModalAlert(r.error || 'Failed to rename table.');
  }
}

function openLinkTablesModal(editOld = null) {
  const tbls = Object.keys(STATE.schema.tables || {});
  if (tbls.length < 2) {
    return toast('You need at least 2 tables in the active database to link them.', true);
  }
  const opts = tbls.map(t => `<option value="${t}">${t}</option>`).join('');
  const isEdit = Boolean(editOld);
  openModal(`
    <h3 style="margin-bottom:6px;">${isEdit ? '✏️ Edit Foreign Key Relationship' : '🔗 Link Two Tables (Foreign Key)'}</h3>
    <p style="font-size:12px;color:var(--muted);margin-bottom:12px;">
      Connect a Foreign Key column (e.g. <code>employee.dept_id</code>) to a Primary/Unique column in another table (e.g. <code>departments.dept_id</code>).
    </p>
    <div id="modalAlertBox" class="modal-alert"></div>
    <div class="grid-2" style="margin-bottom:14px;">
      <div style="background:var(--bg-card);padding:12px;border-radius:10px;border:1px solid var(--border);">
        <div style="font-size:11px;font-weight:700;color:var(--cyan);margin-bottom:6px;">CHILD TABLE (FOREIGN KEY ∞)</div>
        <select id="fkChildTable" class="select" style="width:100%;margin-bottom:8px;" onchange="populateFkCols('child')">${opts}</select>
        <select id="fkChildCol" class="select" style="width:100%;"></select>
      </div>
      <div style="background:var(--bg-card);padding:12px;border-radius:10px;border:1px solid var(--border);">
        <div style="font-size:11px;font-weight:700;color:var(--amber);margin-bottom:6px;">PARENT TABLE (PRIMARY KEY 1)</div>
        <select id="fkParentTable" class="select" style="width:100%;margin-bottom:8px;" onchange="populateFkCols('parent')">${opts}</select>
        <select id="fkParentCol" class="select" style="width:100%;"></select>
      </div>
    </div>
    <div style="display:flex;justify-content:flex-end;gap:8px;">
      <button class="btn" onclick="closeModal()">Cancel</button>
      <button class="btn btn-emerald" onclick="submitLinkTables(${isEdit ? `'${editOld.from_table}','${editOld.from_col}'` : 'null,null'})">
        ${isEdit ? 'Save Relationship Changes' : '🔗 Create Relationship'}
      </button>
    </div>
  `);
  if (isEdit) {
    document.getElementById('fkChildTable').value = editOld.from_table;
    document.getElementById('fkParentTable').value = editOld.to_table;
    populateFkCols('child');
    populateFkCols('parent');
    document.getElementById('fkChildCol').value = editOld.from_col;
    document.getElementById('fkParentCol').value = editOld.to_col;
  } else {
    if (tbls.length > 1) {
      document.getElementById('fkChildTable').value = tbls[1];
      document.getElementById('fkParentTable').value = tbls[0];
    }
    populateFkCols('child');
    populateFkCols('parent');
  }
}

function openEditFkModal(from_table, from_col, to_table, to_col) {
  openLinkTablesModal({ from_table, from_col, to_table, to_col });
}

function populateFkCols(side) {
  const tSel = document.getElementById(side === 'child' ? 'fkChildTable' : 'fkParentTable');
  const cSel = document.getElementById(side === 'child' ? 'fkChildCol' : 'fkParentCol');
  const cols = STATE.schema.tables[tSel.value]?.columns || [];
  cSel.innerHTML = cols.map(c => `<option value="${c.name}">${c.name} (${c.type})${c.pk ? ' [PK]' : ''}</option>`).join('');
  const otherCol = document.getElementById(side === 'child' ? 'fkParentCol' : 'fkChildCol')?.value;
  if (otherCol && cols.some(c => c.name === otherCol)) {
    cSel.value = otherCol;
  }
}

async function submitLinkTables(oldChildTable, oldChildCol) {
  const child_table = document.getElementById('fkChildTable').value;
  const child_col = document.getElementById('fkChildCol').value;
  const parent_table = document.getElementById('fkParentTable').value;
  const parent_col = document.getElementById('fkParentCol').value;

  const r = oldChildTable
    ? await api('/api/schema/edit-fk', { old_child_table: oldChildTable, old_child_col: oldChildCol, child_table, child_col, parent_table, parent_col })
    : await api('/api/schema/link-fk', { child_table, child_col, parent_table, parent_col });

  if (r.ok) {
    closeModal();
    await refreshWorkspace();
    if (document.getElementById('page-erd').classList.contains('active')) renderErd();
    toast(r.message);
  } else {
    showModalAlert(r.error || 'Failed to save Foreign Key.');
  }
}

async function unlinkFkUi(child_table, child_col) {
  if (!confirm(`Unlink Foreign Key on ${child_table}.${child_col}?`)) return;
  const r = await api('/api/schema/unlink-fk', { child_table, child_col });
  if (r.ok) {
    await refreshWorkspace();
    if (document.getElementById('page-erd').classList.contains('active')) renderErd();
    toast(r.message);
  } else {
    toast(r.error || 'Failed to unlink Foreign Key.', true);
  }
}

function openEditColumnModal(tableName, colName) {
  const col = (STATE.schema.tables[tableName]?.columns || []).find(c => c.name === colName);
  if (!col) return;
  openModal(`
    <h3 style="margin-bottom:6px;">✏️ Edit Column &amp; Primary Key in '${tableName}'</h3>
    <p style="font-size:12px;color:var(--muted);margin-bottom:12px;">Rename the column, change its type, or add/remove Primary Key, NOT NULL, or UNIQUE constraints.</p>
    <div id="modalAlertBox" class="modal-alert"></div>
    <div style="display:flex;flex-direction:column;gap:10px;margin-bottom:14px;">
      <div>
        <label style="font-size:11px;font-weight:700;color:var(--muted);">COLUMN NAME</label>
        <input id="editColNewName" class="input mono" style="width:100%;margin-top:4px;" value="${col.name}">
      </div>
      <div>
        <label style="font-size:11px;font-weight:700;color:var(--muted);">DATA TYPE</label>
        <select id="editColNewType" class="select" style="width:100%;margin-top:4px;">
          ${['int','str','float','bool','date'].map(tp => `<option value="${tp}" ${col.type===tp?'selected':''}>${tp}</option>`).join('')}
        </select>
      </div>
      <div style="display:flex;gap:16px;padding-top:4px;flex-wrap:wrap;">
        <label style="font-size:13px;display:flex;align-items:center;gap:6px;"><input type="checkbox" id="editColPk" ${col.pk?'checked':''}> 🔑 Primary Key (PK)</label>
        <label style="font-size:13px;display:flex;align-items:center;gap:6px;"><input type="checkbox" id="editColNn" ${col.not_null?'checked':''}> NOT NULL</label>
        <label style="font-size:13px;display:flex;align-items:center;gap:6px;"><input type="checkbox" id="editColUq" ${col.unique?'checked':''}> UNIQUE</label>
      </div>
    </div>
    <div style="display:flex;justify-content:flex-end;gap:8px;">
      <button class="btn" onclick="closeModal()">Cancel</button>
      <button class="btn btn-emerald" onclick="submitEditColumn('${tableName}', '${colName}')">Save Column Changes</button>
    </div>
  `);
}

async function submitEditColumn(table_name, old_name) {
  const new_name = document.getElementById('editColNewName').value.trim();
  const new_type = document.getElementById('editColNewType').value;
  const is_pk = document.getElementById('editColPk').checked;
  const is_nn = document.getElementById('editColNn').checked;
  const is_uq = document.getElementById('editColUq').checked;
  const r = await api('/api/schema/edit-column', { table_name, old_name, new_name, new_type, is_pk, is_nn, is_uq });
  if (r.ok) {
    closeModal();
    await refreshWorkspace();
    toast(r.message);
  } else {
    showModalAlert(r.error || 'Failed to update column.');
  }
}

async function dropColumnUi(table_name, col_name) {
  if (!confirm(`Drop column '${col_name}' from '${table_name}'? (Can be undone with Ctrl+Z)`)) return;
  const r = await api('/api/schema/drop-column', { table_name, col_name });
  if (r.ok) {
    await refreshWorkspace();
    toast(r.message);
  } else {
    toast(r.error || 'Failed to drop column.', true);
  }
}

function openVisualTableModal() {
  if (!STATE.activeDb) return toast('Create or select a database first.', true);
  const existingTables = Object.keys(STATE.schema.tables || {});
  openModal(`
    <h3 style="margin-bottom:6px;">📐 Visual Table Builder</h3>
    <p style="font-size:12px;color:var(--muted);margin-bottom:12px;">Define columns visually — SQL DDL &amp; Foreign Keys are created automatically.</p>
    <div id="modalAlertBox" class="modal-alert"></div>
    <div style="margin-bottom:12px;">
      <label style="font-size:11px;font-weight:700;color:var(--muted);">TABLE NAME</label>
      <input id="vtName" class="input" style="width:100%;margin-top:4px;" placeholder="e.g. employee" oninput="updateVtPreview()">
    </div>
    <div id="vtColsHost" style="display:flex;flex-direction:column;gap:8px;margin-bottom:10px;"></div>
    <button class="btn btn-cyan btn-sm" onclick="addVtColRow()" style="margin-bottom:12px;">+ Add Column</button>
    <div style="background:var(--bg-input);border:1px solid var(--border);border-radius:8px;padding:10px;margin-bottom:14px;">
      <div style="font-size:10px;font-weight:700;color:var(--muted);margin-bottom:4px;">GENERATED SQL PREVIEW</div>
      <code id="vtSqlPreview" class="mono" style="font-size:12px;color:var(--cyan);">CREATE TABLE ...</code>
    </div>
    <div style="display:flex;justify-content:flex-end;gap:8px;">
      <button class="btn" onclick="closeModal()">Cancel</button>
      <button class="btn btn-emerald" onclick="submitVisualTable()">Create Table</button>
    </div>
  `);
  window._vtExistingTables = existingTables;
  addVtColRow('id', 'int', true, false, '');
  addVtColRow('name', 'str', false, true, '');
}

function addVtColRow(defName = '', defType = 'str', isPk = false, isNn = false, fkRef = '') {
  const host = document.getElementById('vtColsHost');
  const row = document.createElement('div');
  row.style.cssText = 'display:grid;grid-template-columns:1.3fr 0.9fr auto auto 1.2fr auto;gap:6px;align-items:center;';
  const fkOpts = ['<option value="">No FK</option>'].concat(
    (window._vtExistingTables || []).map(t => `<option value="${t}" ${fkRef === t ? 'selected' : ''}>FK → ${t}</option>`)
  ).join('');
  row.innerHTML = `
    <input class="input vt-cname" placeholder="col_name" value="${defName}" oninput="updateVtPreview()">
    <select class="select vt-ctype" onchange="updateVtPreview()">
      <option ${defType==='int'?'selected':''}>int</option>
      <option ${defType==='str'?'selected':''}>str</option>
      <option ${defType==='float'?'selected':''}>float</option>
      <option ${defType==='bool'?'selected':''}>bool</option>
      <option ${defType==='date'?'selected':''}>date</option>
    </select>
    <label style="font-size:11px;display:flex;align-items:center;gap:3px;"><input type="checkbox" class="vt-pk" ${isPk?'checked':''} onchange="updateVtPreview()"> PK</label>
    <label style="font-size:11px;display:flex;align-items:center;gap:3px;"><input type="checkbox" class="vt-nn" ${isNn?'checked':''} onchange="updateVtPreview()"> NN</label>
    <select class="select vt-fk" onchange="updateVtPreview()">${fkOpts}</select>
    <button class="btn btn-rose btn-sm" onclick="this.parentElement.remove();updateVtPreview()">✕</button>
  `;
  host.appendChild(row);
  updateVtPreview();
}

function buildVtSpec() {
  const t = (document.getElementById('vtName')?.value || '').trim() || 'new_table';
  const rows = Array.from(document.querySelectorAll('#vtColsHost > div'));
  const defs = [];
  const fks = [];
  rows.forEach(r => {
    const cn = r.querySelector('.vt-cname').value.trim();
    if (!cn) return;
    const ct = r.querySelector('.vt-ctype').value;
    const pk = r.querySelector('.vt-pk').checked ? ' PK' : '';
    const nn = (!pk && r.querySelector('.vt-nn').checked) ? ' NOT NULL' : '';
    const fkT = r.querySelector('.vt-fk').value;
    defs.push(`${cn} ${ct}${pk}${nn}`);
    if (fkT) {
      const targetCols = STATE.schema.tables[fkT]?.columns || [];
      const pkCol = targetCols.find(c => c.pk)?.name || 'id';
      fks.push({ child_table: t, child_col: cn, parent_table: fkT, parent_col: pkCol });
    }
  });
  return { table: t, createSql: `CREATE TABLE ${t} (${defs.join(', ')})`, fks };
}

function updateVtPreview() {
  const el = document.getElementById('vtSqlPreview');
  if (!el) return;
  const spec = buildVtSpec();
  const fkText = spec.fks.map(f => `\nALTER TABLE ${f.child_table} ADD FOREIGN KEY (${f.child_col}) REFERENCES ${f.parent_table}(${f.parent_col});`).join('');
  el.textContent = spec.createSql + ';' + fkText;
}

async function submitVisualTable() {
  const spec = buildVtSpec();
  const r = await api('/api/sql', { sql: spec.createSql });
  if (r.rc === 0 && !r.output.toLowerCase().includes('error')) {
    for (const fk of spec.fks) {
      await api('/api/schema/link-fk', fk);
    }
    closeModal();
    await refreshWorkspace();
    toast(r.output || 'Table created successfully.');
  } else {
    showModalAlert(r.output || 'Failed to create table.');
  }
}

function openAlterColumnModal() {
  if (!selectedSchemaTable) return;
  openModal(`
    <h3 style="margin-bottom:10px;">Add Column to '${selectedSchemaTable}'</h3>
    <div id="modalAlertBox" class="modal-alert"></div>
    <div style="display:grid;grid-template-columns:1.5fr 1fr;gap:8px;margin-bottom:14px;">
      <input id="altColName" class="input" placeholder="new_column_name">
      <select id="altColType" class="select"><option>str</option><option>int</option><option>float</option><option>bool</option><option>date</option></select>
    </div>
    <div style="display:flex;justify-content:flex-end;gap:8px;">
      <button class="btn" onclick="closeModal()">Cancel</button>
      <button class="btn btn-primary" onclick="submitAlterColumn()">Add Column</button>
    </div>
  `);
}

async function submitAlterColumn() {
  const cn = document.getElementById('altColName').value.trim();
  const ct = document.getElementById('altColType').value;
  if (!cn) return showModalAlert('Please enter a column name.');
  const r = await api('/api/sql', { sql: `ALTER TABLE ${selectedSchemaTable} ADD COLUMN ${cn} ${ct}` });
  if (r.rc === 0) {
    closeModal();
    await refreshWorkspace();
    toast(r.output || 'Column added.');
  } else {
    showModalAlert(r.output || 'Failed to add column.');
  }
}

async function dropInspectedTable() {
  if (!selectedSchemaTable) return;
  if (!confirm(`Drop table '${selectedSchemaTable}' permanently? (Can be undone with Ctrl+Z)`)) return;
  const r = await api('/api/sql', { sql: `DROP TABLE ${selectedSchemaTable}` });
  selectedSchemaTable = null;
  await refreshWorkspace();
  toast(r.output || 'Table dropped.');
}

/* ==================== DATA GRID BROWSER ==================== */
function populateTableDropdowns() {
  const tbls = Object.keys(STATE.schema.tables || {});
  const opts = tbls.length ? tbls.map(t => `<option value="${t}">${t}</option>`).join('') : '<option value="">(No Tables)</option>';
  ['browserTableSelect', 'qbTable1', 'idxTable', 'csvTargetTable'].forEach(id => {
    const el = document.getElementById(id);
    if (el) {
      const prev = el.value;
      el.innerHTML = opts;
      if (tbls.includes(prev)) el.value = prev;
    }
  });
  const qb2 = document.getElementById('qbTable2');
  if (qb2) {
    qb2.innerHTML = '<option value="">-- None (Single Table) --</option>' + tbls.map(t => `<option value="${t}">${t}</option>`).join('');
  }
}

async function loadBrowserTable() {
  const t = document.getElementById('browserTableSelect').value;
  const wrap = document.getElementById('browserGridWrap');
  if (!STATE.activeDb || !t) {
    wrap.innerHTML = '<p style="padding:24px;color:var(--muted);">No table selected.</p>';
    return;
  }
  const data = await api(`/api/rows?db=${encodeURIComponent(STATE.activeDb)}&table=${encodeURIComponent(t)}`);
  STATE.browserCols = data.columns || [];
  STATE.browserRows = data.rows || [];
  filterBrowserRows();
}

function filterBrowserRows() {
  const q = (document.getElementById('browserSearch').value || '').toLowerCase();
  if (!q) {
    STATE.filteredRows = STATE.browserRows;
  } else {
    STATE.filteredRows = STATE.browserRows.filter(r => Object.values(r).some(v => String(v).toLowerCase().includes(q)));
  }
  renderBrowserGrid(STATE.filteredRows);
}

function renderBrowserGrid(rows) {
  const wrap = document.getElementById('browserGridWrap');
  const cols = STATE.browserCols;
  const isGuest = STATE.role === 'GUEST';
  if (!cols.length) {
    wrap.innerHTML = '<p style="padding:24px;color:var(--muted);">Empty schema.</p>';
    return;
  }
  wrap.innerHTML = `
    <table>
      <thead>
        <tr>
          ${cols.map(c => `<th>${c.name} ${c.pk ? '<span class="badge badge-pk">PK</span>' : ''} ${c.fk ? '<span class="badge badge-fk">FK</span>' : ''}</th>`).join('')}
          ${isGuest ? '' : '<th style="text-align:right;">Actions</th>'}
        </tr>
      </thead>
      <tbody>
        ${rows.length ? rows.map((r, idx) => `
          <tr>
            ${cols.map(c => `<td class="mono">${escapeHtml(r[c.name] ?? '')}</td>`).join('')}
            ${isGuest ? '' : `
              <td style="text-align:right;white-space:nowrap;">
                <button class="btn btn-cyan btn-sm" onclick="openEditRowModal(${idx})">Edit</button>
                <button class="btn btn-rose btn-sm" onclick="deleteRowUi(${idx})">Delete</button>
              </td>
            `}
          </tr>
        `).join('') : `<tr><td colspan="${cols.length + (isGuest ? 0 : 1)}" style="text-align:center;color:var(--muted);padding:24px;">No rows found.</td></tr>`}
      </tbody>
    </table>
  `;
}

function escapeHtml(str) {
  return String(str).replace(/[&<>"']/g, m => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[m]));
}

function openInsertRowModal() {
  const t = document.getElementById('browserTableSelect').value;
  if (!t || !STATE.browserCols.length) return toast('Select a table first.', true);
  openModal(`
    <h3 style="margin-bottom:6px;">➕ Insert Row into '${t}'</h3>
    <p style="font-size:12px;color:var(--muted);margin-bottom:12px;">Fill in the values below — data types &amp; Foreign Key constraints are validated automatically.</p>
    <div id="modalAlertBox" class="modal-alert"></div>
    <div style="display:flex;flex-direction:column;gap:10px;margin-bottom:16px;">
      ${STATE.browserCols.map(c => `
        <div>
          <label style="font-size:12px;font-weight:700;">${c.name} <span style="color:var(--cyan);font-weight:400;">(${c.type})</span> ${c.pk ? '<span class="badge badge-pk">PK</span>' : ''} ${c.fk ? `<span class="badge badge-fk">FK → ${c.target}</span>` : ''}</label>
          <input class="input ins-field" data-col="${c.name}" data-type="${c.type}" style="width:100%;margin-top:4px;" placeholder="Enter ${c.name}...">
        </div>
      `).join('')}
    </div>
    <div style="display:flex;justify-content:flex-end;gap:8px;">
      <button class="btn" onclick="closeModal()">Cancel</button>
      <button class="btn btn-emerald" onclick="submitInsertRow()">Insert Record</button>
    </div>
  `);
}

function formatSqlVal(val, type) {
  const v = String(val ?? '').trim();
  if (type === 'int' || type === 'float') return v === '' ? '0' : v;
  return `'${v.replace(/'/g, "''")}'`;
}

async function submitInsertRow() {
  const t = document.getElementById('browserTableSelect').value;
  const inputs = Array.from(document.querySelectorAll('.ins-field'));
  const vals = inputs.map(inp => formatSqlVal(inp.value, inp.dataset.type));
  const r = await api('/api/sql', { sql: `INSERT INTO ${t} VALUES (${vals.join(', ')})` });
  if (r.rc === 0 && !r.output.toLowerCase().includes('error') && !r.output.toLowerCase().includes('violation')) {
    closeModal();
    await refreshWorkspace();
    await loadBrowserTable();
    toast(r.output || 'Row inserted.');
  } else {
    showModalAlert(r.output || 'Insert failed.');
  }
}

function openEditRowModal(idx) {
  const t = document.getElementById('browserTableSelect').value;
  const row = STATE.filteredRows[idx];
  if (!row) return;
  const pkCol = STATE.browserCols.find(c => c.pk);
  openModal(`
    <h3 style="margin-bottom:10px;">✏️ Edit Row in '${t}'</h3>
    <div id="modalAlertBox" class="modal-alert"></div>
    <div style="display:flex;flex-direction:column;gap:10px;margin-bottom:16px;">
      ${STATE.browserCols.map(c => `
        <div>
          <label style="font-size:12px;font-weight:700;">${c.name} <span style="color:var(--cyan);">(${c.type})</span> ${c.pk ? '<span class="badge badge-pk">PK</span>' : ''} ${c.fk ? `<span class="badge badge-fk">FK → ${c.target}</span>` : ''}</label>
          <input class="input upd-field" data-col="${c.name}" data-type="${c.type}" data-orig="${escapeHtml(row[c.name] ?? '')}" value="${escapeHtml(row[c.name] ?? '')}" ${pkCol && c.name === pkCol.name ? 'readonly style="width:100%;margin-top:4px;opacity:0.65;"' : 'style="width:100%;margin-top:4px;"'}>
        </div>
      `).join('')}
    </div>
    <div style="display:flex;justify-content:flex-end;gap:8px;">
      <button class="btn" onclick="closeModal()">Cancel</button>
      <button class="btn btn-primary" onclick="submitEditRow(${pkCol ? `'${pkCol.name}'` : 'null'})">Save Changes</button>
    </div>
  `);
}

async function submitEditRow(pkName) {
  const t = document.getElementById('browserTableSelect').value;
  const allInputs = Array.from(document.querySelectorAll('.upd-field'));
  const changedInputs = allInputs.filter(i => (!pkName || i.dataset.col !== pkName) && i.value !== i.dataset.orig);
  if (!changedInputs.length) {
    closeModal();
    return toast('No changes were made.');
  }
  const whereClause = pkName
    ? (() => { const p = allInputs.find(i => i.dataset.col === pkName); return `${pkName} = ${formatSqlVal(p.dataset.orig, p.dataset.type)}`; })()
    : allInputs.map(i => `${i.dataset.col} = ${formatSqlVal(i.dataset.orig, i.dataset.type)}`).join(' AND ');

  // Execute one single-column UPDATE per modified field so Bash engine never concatenates SET assignments
  const stmts = changedInputs.map(i => `UPDATE ${t} SET ${i.dataset.col} = ${formatSqlVal(i.value, i.dataset.type)} WHERE ${whereClause};`);
  const r = await api('/api/script', { script: stmts.join('\n') });
  if (r.rc === 0 && !r.output.toLowerCase().includes('error') && !r.output.toLowerCase().includes('violation')) {
    closeModal();
    await refreshWorkspace();
    await loadBrowserTable();
    toast(r.output || 'Row updated.');
  } else {
    showModalAlert(r.output || 'Update failed.');
  }
}

async function deleteRowUi(idx) {
  const t = document.getElementById('browserTableSelect').value;
  const row = STATE.filteredRows[idx];
  if (!row) return;
  const pkCol = STATE.browserCols.find(c => c.pk);
  const whereClause = pkCol
    ? `${pkCol.name} = ${formatSqlVal(row[pkCol.name], pkCol.type)}`
    : STATE.browserCols.map(c => `${c.name} = ${formatSqlVal(row[c.name], c.type)}`).join(' AND ');
  if (!confirm(`Delete row where ${whereClause}? (Can be undone with Ctrl+Z)`)) return;
  const r = await api('/api/sql', { sql: `DELETE FROM ${t} WHERE ${whereClause}` });
  if (r.rc === 0 && !r.output.toLowerCase().includes('violation')) {
    await refreshWorkspace();
    await loadBrowserTable();
    toast(r.output || 'Row deleted.');
  } else {
    toast(r.output || 'Cannot delete row.', true);
  }
}

function exportCurrentTableCsv() {
  const t = document.getElementById('browserTableSelect').value;
  if (!t || !STATE.browserCols.length) return toast('Select a table first.', true);
  const header = STATE.browserCols.map(c => c.name).join(',');
  const lines = STATE.browserRows.map(r => STATE.browserCols.map(c => `"${String(r[c.name] ?? '').replace(/"/g, '""')}"`).join(','));
  const blob = new Blob([header + '\n' + lines.join('\n')], { type: 'text/csv;charset=utf-8;' });
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob);
  a.download = `${STATE.activeDb}_${t}.csv`;
  a.click();
  toast(`Exported ${t}.csv`);
}

/* ==================== VISUAL ERD DIAGRAM ==================== */
function autoLayoutErd() {
  STATE.erdPositions = {};
  renderErd();
}

function renderErd() {
  const layer = document.getElementById('erdCardsLayer');
  const svg = document.getElementById('erdLines');
  const isGuest = STATE.role === 'GUEST';
  layer.innerHTML = '';
  svg.innerHTML = '';

  const tables = STATE.schema.tables || {};
  const tNames = Object.keys(tables);
  if (!tNames.length) {
    layer.innerHTML = '<div style="position:absolute;inset:0;display:flex;align-items:center;justify-content:center;color:var(--muted);">No tables in active database yet.</div>';
  } else {
    tNames.forEach((t, idx) => {
      if (!STATE.erdPositions[t]) {
        STATE.erdPositions[t] = { x: 45 + (idx % 3) * 330, y: 35 + Math.floor(idx / 3) * 230 };
      }
      const pos = STATE.erdPositions[t];
      const info = tables[t];
      const card = document.createElement('div');
      card.className = 'erd-entity';
      card.style.left = pos.x + 'px';
      card.style.top = pos.y + 'px';
      card.dataset.table = t;
      card.innerHTML = `
        <div class="erd-head"><span>${t.toUpperCase()}</span><span style="font-size:11px;opacity:0.85;">${info.row_count} rows</span></div>
        ${info.columns.map(c => `
          <div class="erd-col">
            <span>
              ${c.pk ? '<strong style="color:var(--amber);margin-right:5px;">🔑 PK</strong>' : ''}
              ${c.fk ? '<strong style="color:var(--cyan);margin-right:5px;">🔗 FK</strong>' : ''}
              <strong class="mono">${c.name}</strong>
            </span>
            <span class="mono" style="color:var(--muted);">${c.type}</span>
          </div>
        `).join('')}
      `;
      makeErdDraggable(card, t);
      layer.appendChild(card);
    });
    drawErdConnectors();
  }

  const relBar = document.getElementById('erdRelationsBar');
  const rels = STATE.schema.relations || [];
  if (relBar) {
    relBar.innerHTML = rels.length
      ? `<div style="display:flex;flex-wrap:wrap;gap:10px;">${rels.map(r => `
          <div style="background:var(--bg-card);border:1px solid var(--border);border-radius:9px;padding:8px 12px;display:flex;align-items:center;gap:10px;font-size:12px;">
            <span class="mono"><strong>${r.from_table}.${r.from_col}</strong> <span style="color:var(--cyan);">(∞)</span> → <span style="color:var(--amber);"><strong>${r.to_table}.${r.to_col}</strong> (1)</span></span>
            ${isGuest ? '' : `
              <button class="btn btn-cyan btn-sm" onclick="openEditFkModal('${r.from_table}','${r.from_col}','${r.to_table}','${r.to_col}')" title="Edit Relationship">✏️ Edit</button>
              <button class="btn btn-rose btn-sm" onclick="unlinkFkUi('${r.from_table}','${r.from_col}')" title="Delete / Unlink Relationship">🗑️ Unlink</button>
            `}
          </div>
        `).join('')}</div>`
      : '<span style="color:var(--muted);font-size:12px;">No active Foreign Keys yet. Click "🔗 Link Two Tables (FK)" above to connect two tables.</span>';
  }
}

function makeErdDraggable(el, tName) {
  let startX, startY, origX, origY;
  el.onmousedown = (e) => {
    startX = e.clientX; startY = e.clientY;
    origX = STATE.erdPositions[tName].x; origY = STATE.erdPositions[tName].y;
    document.onmousemove = (ev) => {
      STATE.erdPositions[tName].x = Math.max(10, origX + (ev.clientX - startX));
      STATE.erdPositions[tName].y = Math.max(10, origY + (ev.clientY - startY));
      el.style.left = STATE.erdPositions[tName].x + 'px';
      el.style.top = STATE.erdPositions[tName].y + 'px';
      drawErdConnectors();
    };
    document.onmouseup = () => { document.onmousemove = null; document.onmouseup = null; };
  };
}

function drawErdConnectors() {
  const svg = document.getElementById('erdLines');
  const rels = STATE.schema.relations || [];
  let paths = '';
  rels.forEach(r => {
    const p1 = STATE.erdPositions[r.from_table];
    const p2 = STATE.erdPositions[r.to_table];
    if (!p1 || !p2) return;
    const x1 = p1.x + 127, y1 = p1.y + 60;
    const x2 = p2.x + 127, y2 = p2.y + 60;
    const midX = (x1 + x2) / 2;
    paths += `<path d="M ${x1} ${y1} L ${midX} ${y1} L ${midX} ${y2} L ${x2} ${y2}" fill="none" stroke="#38bdf8" stroke-width="2.2" />`;
    paths += `<circle cx="${x1}" cy="${y1}" r="4" fill="#38bdf8" />`;
    paths += `<circle cx="${x2}" cy="${y2}" r="4" fill="#f59e0b" />`;
    paths += `<text x="${midX}" y="${(y1+y2)/2 - 6}" fill="#f59e0b" font-size="11" font-family="Consolas" font-weight="bold" text-anchor="middle">${r.from_col} → ${r.to_col} (∞ : 1)</text>`;
  });
  svg.innerHTML = paths;
}

async function exportErdText() {
  const r = await api('/api/erd/export', {});
  toast(r.message || 'ERD exported.');
}

/* ==================== SQL STUDIO & VISUAL JOIN BUILDER ==================== */
function switchSqlMode(mode) {
  document.getElementById('sqlEditorPane').style.display = mode === 'editor' ? 'block' : 'none';
  document.getElementById('sqlBuilderPane').style.display = mode === 'builder' ? 'block' : 'none';
  document.getElementById('tabSqlBtn').className = mode === 'editor' ? 'btn btn-primary' : 'btn';
  document.getElementById('tabBuilderBtn').className = mode === 'builder' ? 'btn btn-primary' : 'btn';
  if (mode === 'builder') onQbTableChange();
}

function insertSnippet(s) {
  const ed = document.getElementById('sqlInput');
  ed.value = s;
  ed.focus();
}

async function runSqlEditor() {
  const sql = document.getElementById('sqlInput').value.trim();
  if (!sql) return;
  const r = await api('/api/sql', { sql });
  document.getElementById('sqlMeta').textContent = `DB: ${STATE.activeDb || 'None'} • ${r.ms} ms`;
  document.getElementById('sqlOutput').textContent = r.output || '(Query executed successfully)';
  if (!r.ok) {
    toast(r.output || 'SQL execution error.', true);
  } else {
    await refreshWorkspace();
    toast(`Executed SQL in ${r.ms} ms`);
  }
}

function onQbTableChange() {
  const t1 = document.getElementById('qbTable1').value;
  const cols = (STATE.schema.tables[t1]?.columns || []).map(c => c.name);
  const wCol = document.getElementById('qbWhereCol');
  const oCol = document.getElementById('qbOrderCol');
  wCol.innerHTML = '<option value="">-- No Filter --</option>' + cols.map(c => `<option value="${c}">${c}</option>`).join('');
  oCol.innerHTML = '<option value="">-- Default Order --</option>' + cols.map(c => `<option value="${c}">${c}</option>`).join('');
  updateQbPreview();
}

function buildVisualQbSql() {
  const t1 = document.getElementById('qbTable1').value;
  if (!t1) return 'SELECT * FROM table';
  const t2 = document.getElementById('qbTable2').value;
  const jType = document.getElementById('qbJoinType').value;
  let sql = `SELECT * FROM ${t1}`;
  if (t2 && t2 !== t1) {
    const rel = (STATE.schema.relations || []).find(r => (r.from_table === t1 && r.to_table === t2) || (r.from_table === t2 && r.to_table === t1));
    if (rel) {
      sql += ` ${jType} ${t2} ON ${rel.from_table}.${rel.from_col} = ${rel.to_table}.${rel.to_col}`;
    } else {
      const c1 = STATE.schema.tables[t1]?.columns[0]?.name || 'id';
      const c2 = STATE.schema.tables[t2]?.columns[0]?.name || 'id';
      sql += ` ${jType} ${t2} ON ${t1}.${c1} = ${t2}.${c2}`;
    }
  }
  const wc = document.getElementById('qbWhereCol').value;
  const wo = document.getElementById('qbWhereOp').value;
  const wv = document.getElementById('qbWhereVal').value.trim();
  if (wc && wv) {
    const formatted = isNaN(Number(wv)) ? `'${wv}'` : wv;
    sql += ` WHERE ${t1}.${wc} ${wo} ${formatted}`;
  }
  const oc = document.getElementById('qbOrderCol').value;
  const od = document.getElementById('qbOrderDir').value;
  if (oc) sql += ` ORDER BY ${t1}.${oc} ${od}`;
  return sql + ';';
}

function updateQbPreview() {
  document.getElementById('qbGeneratedSql').textContent = buildVisualQbSql();
}

async function runVisualBuilderQuery() {
  const sql = buildVisualQbSql();
  const r = await api('/api/sql', { sql });
  document.getElementById('sqlMeta').textContent = `Visual Query • ${r.ms} ms`;
  document.getElementById('sqlOutput').textContent = `> ${sql}\n\n${r.output || '(Empty result)'}`;
  toast(`Executed built query in ${r.ms} ms`);
}

/* ==================== ENTERPRISE ENGINE ==================== */
function populateIdxCols() {
  const t = document.getElementById('idxTable')?.value;
  const cols = (STATE.schema.tables[t]?.columns || []).map(c => c.name);
  const el = document.getElementById('idxCol');
  if (el) el.innerHTML = cols.map(c => `<option value="${c}">${c}</option>`).join('');
}

function renderIndexesList() {
  const idxs = STATE.schema.indexes || [];
  const el = document.getElementById('activeIndexesList');
  if (!idxs.length) {
    el.innerHTML = '<span style="font-size:12px;color:var(--muted);">No indexes created yet in active DB.</span>';
    return;
  }
  el.innerHTML = idxs.map(ix => `
    <span class="badge badge-admin" style="padding:5px 10px;">
      ⚡ ${ix}
      <button onclick="dropIndexUi('${ix}')" style="background:none;border:none;color:var(--rose);font-weight:800;cursor:pointer;margin-left:4px;" title="Drop Index">✕</button>
    </span>
  `).join('');
}

async function createIndexUi() {
  const t = document.getElementById('idxTable').value;
  const c = document.getElementById('idxCol').value;
  if (!t || !c) return;
  const r = await api('/api/sql', { sql: `CREATE INDEX ${t}(${c})` });
  await refreshWorkspace();
  renderIndexesList();
  document.getElementById('explainOut').textContent = r.output || `Index created on ${t}(${c}).`;
  toast(`Index built on ${t}(${c})`);
}

async function dropIndexUi(idxName) {
  if (!confirm(`Drop index '${idxName}'?`)) return;
  const r = await api('/api/enterprise/drop-index', { name: idxName });
  await refreshWorkspace();
  renderIndexesList();
  toast(r.message || 'Index dropped.');
}

async function runExplainUi() {
  const q = document.getElementById('explainQueryInput').value.trim();
  if (!q) return;
  const r = await api('/api/sql', { sql: `EXPLAIN ${q}` });
  document.getElementById('explainOut').textContent = r.output || '';
}

function queueAcidStmt() {
  const cmd = document.getElementById('acidCmdInput').value.trim().replace(/;$/, '');
  if (!cmd) return;
  STATE.acidQueue.push(cmd + ';');
  document.getElementById('acidQueueBox').textContent = 'BEGIN;\n  ' + STATE.acidQueue.join('\n  ');
}

function resetAcidQueue() {
  STATE.acidQueue = [];
  document.getElementById('acidQueueBox').textContent = 'BEGIN;\n-- Queue DML statements above, then Commit or Rollback';
}

async function execAcid(action) {
  if (!STATE.acidQueue.length) return toast('Queue at least one DML statement first.', true);
  const script = `BEGIN;\n${STATE.acidQueue.join('\n')}\n${action};`;
  const r = await api('/api/script', { script });
  document.getElementById('acidQueueBox').textContent = `${script}\n\n[Engine Response]: ${r.output || action + ' completed.'}`;
  STATE.acidQueue = [];
  await refreshWorkspace();
  if (!r.ok) toast(r.output || 'Transaction failed.', true);
  else toast(`Transaction ${action} executed.`);
}

function renderViewsTriggersList() {
  const wrap = document.getElementById('viewsTriggersList');
  if (!wrap) return;
  const views = STATE.schema.views || [];
  const trgs = STATE.schema.triggers || [];
  if (!views.length && !trgs.length) {
    wrap.innerHTML = '';
    return;
  }
  wrap.innerHTML = views.map(v => `
    <div style="display:flex;justify-content:space-between;align-items:center;background:var(--bg-card);padding:6px 10px;border-radius:7px;margin-bottom:4px;font-size:12px;">
      <span>👁️ View: <strong class="mono">${v.name}</strong></span>
      <button class="btn btn-rose btn-sm" onclick="dropViewOrTriggerUi('view','${v.name}')">Drop</button>
    </div>
  `).join('') + trgs.map(t => `
    <div style="display:flex;justify-content:space-between;align-items:center;background:var(--bg-card);padding:6px 10px;border-radius:7px;margin-bottom:4px;font-size:12px;">
      <span>⚙️ Trigger: <strong class="mono">${t.name}</strong></span>
      <button class="btn btn-rose btn-sm" onclick="dropViewOrTriggerUi('trigger','${t.name}')">Drop</button>
    </div>
  `).join('');
}

async function createViewUi() {
  const vn = document.getElementById('viewName').value.trim();
  const vs = document.getElementById('viewSql').value.trim();
  if (!vn || !vs) return;
  const r = await api('/api/sql', { sql: `CREATE VIEW ${vn} AS ${vs}` });
  document.getElementById('vtOut').textContent = r.output || `View '${vn}' created.`;
  await refreshWorkspace();
  renderViewsTriggersList();
  toast(`View '${vn}' created.`);
}

async function createTriggerUi() {
  const ts = document.getElementById('trigSql').value.trim();
  if (!ts) return;
  const r = await api('/api/sql', { sql: ts });
  document.getElementById('vtOut').textContent = r.output || 'Trigger registered.';
  await refreshWorkspace();
  renderViewsTriggersList();
  toast('Trigger registered.');
}

async function dropViewOrTriggerUi(kind, name) {
  if (!confirm(`Drop ${kind} '${name}'?`)) return;
  const r = await api('/api/enterprise/drop-vt', { kind, name });
  await refreshWorkspace();
  renderViewsTriggersList();
  toast(r.message || 'Dropped.');
}

async function importCsvUi() {
  const t = document.getElementById('csvTargetTable').value;
  const file = document.getElementById('csvFileInput').files[0];
  if (!t || !file) return toast('Select a target table and CSV file.', true);
  const text = await file.text();
  const r = await api('/api/csv/import', { table: t, csv: text });
  document.getElementById('csvOut').textContent = r.output || '';
  await refreshWorkspace();
  toast(`Imported ${r.inserted || 0} row(s) into ${t}`);
}

/* ==================== SECURITY, WAL, BACKUP & QA ==================== */
async function loadUsers() {
  const r = await api('/api/users');
  const users = r.users || [];
  const isAdmin = STATE.role === 'ADMIN';
  const wrap = document.getElementById('usersTableWrap');
  wrap.innerHTML = `
    <table>
      <thead>
        <tr>
          <th>Username</th>
          <th>Role</th>
          <th>SHA-256 Hash</th>
          ${isAdmin ? '<th style="text-align:right;">Actions</th>' : ''}
        </tr>
      </thead>
      <tbody>
        ${users.map(u => `
          <tr>
            <td class="mono"><strong>${escapeHtml(u.username)}</strong></td>
            <td><span class="badge ${u.role==='ADMIN'?'badge-admin':(u.role==='DEVELOPER'?'badge-dev':'badge-guest')}">${u.role}</span></td>
            <td class="mono" style="font-size:11px;color:var(--muted);">${u.hash_preview}</td>
            ${isAdmin ? `
              <td style="text-align:right;white-space:nowrap;">
                <button class="btn btn-cyan btn-sm" onclick="openUserModal('${escapeHtml(u.username)}','${u.role}')">✏️ Edit</button>
                <button class="btn btn-rose btn-sm" onclick="deleteUserUi('${escapeHtml(u.username)}')">Delete</button>
              </td>
            ` : ''}
          </tr>
        `).join('')}
      </tbody>
    </table>
  `;
}

function updateRolePermPreview() {
  const role = document.getElementById('newURole')?.value || 'GUEST';
  const box = document.getElementById('rolePermPreview');
  if (!box) return;
  const desc = {
    GUEST: '👁️ GUEST: Read-Only Portal — Can inspect schemas, view ERDs, browse & export CSV, and run SELECT queries. All write/DDL/Admin tools are hidden.',
    DEVELOPER: '🛠️ DEVELOPER: Engineering Access — Can create/alter tables, manage PK/FKs, CRUD rows, run SQL & ACID transactions, and build indexes/views. Cannot manage users or drop databases.',
    ADMIN: '👑 ADMIN: Full Governance — Unrestricted access to all databases, schemas, data, backups, QA tests, and RBAC user management.'
  };
  box.textContent = desc[role] || '';
}

function openUserModal(editUsername = '', editRole = 'DEVELOPER') {
  const isEdit = Boolean(editUsername);
  openModal(`
    <h3 style="margin-bottom:10px;">${isEdit ? `✏️ Edit User '${editUsername}'` : 'Create RBAC User'}</h3>
    <div id="modalAlertBox" class="modal-alert"></div>
    <div style="display:flex;flex-direction:column;gap:10px;margin-bottom:12px;">
      <input id="newUName" class="input" placeholder="Username" value="${escapeHtml(editUsername)}" ${isEdit ? 'readonly style="opacity:0.7;"' : ''}>
      <input id="newUPass" type="password" class="input" placeholder="${isEdit ? 'New Password (leave blank to keep current)' : 'Password'}">
      <select id="newURole" class="select" onchange="updateRolePermPreview()">
        <option value="ADMIN" ${editRole==='ADMIN'?'selected':''}>ADMIN (Full Access)</option>
        <option value="DEVELOPER" ${editRole==='DEVELOPER'?'selected':''}>DEVELOPER (Schema &amp; Data Engineer)</option>
        <option value="GUEST" ${editRole==='GUEST'?'selected':''}>GUEST (Read-Only Dashboard)</option>
      </select>
    </div>
    <div id="rolePermPreview" style="background:var(--bg-card);border:1px solid var(--border);border-radius:8px;padding:10px 12px;font-size:12px;color:var(--cyan);margin-bottom:14px;line-height:1.45;"></div>
    <div style="display:flex;justify-content:flex-end;gap:8px;">
      <button class="btn" onclick="closeModal()">Cancel</button>
      <button class="btn btn-primary" onclick="submitSaveUser()">${isEdit ? 'Save Changes' : 'Create User'}</button>
    </div>
  `);
  updateRolePermPreview();
}

async function submitSaveUser() {
  const username = document.getElementById('newUName').value.trim();
  const password = document.getElementById('newUPass').value;
  const role = document.getElementById('newURole').value;
  if (!username) return showModalAlert('Username is required.');
  const r = await api('/api/users/save', { username, password, role });
  if (r.ok) {
    closeModal();
    await refreshWorkspace();
    await loadUsers();
    toast(r.message);
  } else {
    showModalAlert(r.error || 'Failed to save user.');
  }
}

async function deleteUserUi(username) {
  if (!confirm(`Delete RBAC user '${username}'? (Can be undone with Ctrl+Z)`)) return;
  const r = await api('/api/users/delete', { username });
  if (r.ok) {
    await refreshWorkspace();
    await loadUsers();
    toast(r.message);
  } else {
    toast(r.error || 'Failed to delete user.', true);
  }
}

async function loadWalLog() {
  if (!STATE.activeDb) return;
  const r = await api('/api/wal?db=' + encodeURIComponent(STATE.activeDb));
  document.getElementById('walBox').textContent = r.wal || '(audit.wal is empty)';
}

async function loadBackups() {
  const r = await api('/api/backups');
  const list = r.backups || [];
  const isAdmin = STATE.role === 'ADMIN';
  const el = document.getElementById('backupsList');
  if (!list.length) {
    el.innerHTML = '<p style="color:var(--muted);font-size:12px;">No backup snapshots yet. Click "+ Create Backup Snapshot".</p>';
    return;
  }
  el.innerHTML = list.map(b => `
    <div style="background:var(--bg-card);border:1px solid var(--border);border-radius:8px;padding:9px 12px;margin-bottom:6px;display:flex;justify-content:space-between;align-items:center;gap:8px;">
      <div>
        <div class="mono" style="font-size:12px;font-weight:700;">${b.name}</div>
        <div class="mono" style="font-size:10px;color:var(--muted);">SHA-256: ${b.sha256.slice(0,24)}...</div>
      </div>
      <div style="display:flex;gap:6px;">
        <button class="btn btn-cyan btn-sm" onclick="restoreBackupUi('${b.name}')">Restore</button>
        ${isAdmin ? `<button class="btn btn-rose btn-sm" onclick="deleteBackupUi('${b.name}')">Delete</button>` : ''}
      </div>
    </div>
  `).join('');
}

async function createBackupUi() {
  if (!STATE.activeDb) return toast('No active database to backup.', true);
  const r = await api('/api/backups/create', {});
  await loadBackups();
  toast(`Snapshot created: ${r.name}`);
}

async function restoreBackupUi(name) {
  if (!confirm(`Restore backup snapshot '${name}'? (Current state is saved to Undo stack)`)) return;
  const r = await api('/api/backups/restore', { name });
  await refreshWorkspace();
  toast(r.message || 'Backup restored.');
}

async function deleteBackupUi(name) {
  if (!confirm(`Delete backup archive '${name}'?`)) return;
  const r = await api('/api/backups/delete', { name });
  await loadBackups();
  toast(r.message || 'Backup deleted.');
}

async function runFullQaSuite() {
  const box = document.getElementById('qaBox');
  const badge = document.getElementById('qaBadge');
  badge.textContent = 'RUNNING...';
  box.textContent = 'Running all 26 Bash Engine tests + GUI integration checks...\n';
  const r = await api('/api/qa', {});
  box.textContent = r.output || '';
  badge.textContent = r.ok ? 'ALL PASSED ✔' : 'CHECK OUTPUT';
  badge.className = r.ok ? 'badge badge-admin' : 'badge badge-guest';
  toast(r.ok ? 'All automated tests passed!' : 'QA suite completed.');
}
</script>
</body>
</html>
"""

# ==================== HTTP API SERVER ====================
class ThreadingHTTPServer(ThreadingMixIn, HTTPServer):
    daemon_threads = True

class BashQLHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def _send_json(self, obj, code=200):
        obj["undo"] = undo_status()
        data = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _send_html(self, html):
        data = html.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        qs = urllib.parse.parse_qs(parsed.query)
        path = parsed.path

        if path == "/" or path == "/index.html":
            return self._send_html(HTML_APP)
        if path == "/api/health":
            return self._send_json({"ok": True, "version": "3.3"})
        if path == "/api/state":
            return self._send_json({"databases": get_databases_info()})
        if path == "/api/schema":
            db = (qs.get("db") or [""])[0]
            return self._send_json(parse_db_schema(db))
        if path == "/api/rows":
            db = (qs.get("db") or [""])[0]
            tbl = (qs.get("table") or [""])[0]
            return self._send_json(get_table_rows(db, tbl))
        if path == "/api/users":
            return self._send_json({"users": list_rbac_users()})
        if path == "/api/wal":
            db = (qs.get("db") or [""])[0]
            wp = os.path.join(DB_ROOT, db, "audit.wal")
            txt = open(wp, "r", encoding="utf-8", errors="ignore").read() if os.path.exists(wp) else ""
            return self._send_json({"wal": txt})
        if path == "/api/backups":
            items = []
            for fn in sorted(os.listdir(BACKUP_DIR), reverse=True):
                if fn.endswith(".tar.gz"):
                    sf = os.path.join(BACKUP_DIR, fn + ".sha256")
                    sha = open(sf).read().split()[0] if os.path.exists(sf) else "N/A"
                    items.append({"name": fn, "sha256": sha})
            return self._send_json({"backups": items})

        self._send_json({"error": "Not found"}, 404)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(length).decode("utf-8") if length else "{}"
        body = json.loads(raw or "{}")
        user = body.get("_user") or "Ahmed"
        role = body.get("_role") or "ADMIN"
        db = body.get("_db") or ""
        path = urllib.parse.urlparse(self.path).path

        if path == "/api/login":
            res = verify_credentials(body.get("username", ""), body.get("password", ""))
            if res:
                return self._send_json({"ok": True, "user": res[0], "role": res[1]})
            return self._send_json({"ok": False, "error": "Invalid username or password. Use Ahmed / ahmed or guest / ahmed."})

        if path == "/api/undo":
            return self._send_json(perform_undo(user, role))

        if path == "/api/redo":
            return self._send_json(perform_redo(user, role))

        if path == "/api/demo":
            return self._send_json(seed_demo_database(user, role))

        if path == "/api/db/create":
            name = (body.get("name") or "").strip()
            if not name or not re.match(r'^[a-zA-Z0-9_]+$', name):
                return self._send_json({"ok": False, "error": "Invalid database name (use letters, numbers, underscores)."})
            if role == "GUEST":
                return self._send_json({"ok": False, "error": "Permission denied for GUEST role."})
            push_undo_step(f"Create database '{name}'", "db", name)
            os.makedirs(os.path.join(DB_ROOT, name), exist_ok=True)
            return self._send_json({"ok": True, "name": name})

        if path == "/api/db/rename":
            old_name = (body.get("old_name") or "").strip()
            new_name = (body.get("new_name") or "").strip()
            if role == "GUEST":
                return self._send_json({"ok": False, "error": "Permission denied for GUEST role."})
            if not new_name or not re.match(r'^[a-zA-Z0-9_]+$', new_name):
                return self._send_json({"ok": False, "error": "Invalid database name."})
            p_old = os.path.join(DB_ROOT, old_name)
            p_new = os.path.join(DB_ROOT, new_name)
            if not os.path.isdir(p_old):
                return self._send_json({"ok": False, "error": "Source database not found."})
            if os.path.exists(p_new):
                return self._send_json({"ok": False, "error": f"Database '{new_name}' already exists."})
            push_undo_step(f"Rename database '{old_name}' → '{new_name}'", "db_rename", "", {"old_name": old_name, "new_name": new_name})
            os.rename(p_old, p_new)
            return self._send_json({"ok": True, "name": new_name})

        if path == "/api/db/drop":
            name = (body.get("name") or "").strip()
            if role != "ADMIN":
                return self._send_json({"ok": False, "error": "Permission Denied: Only ADMIN can drop databases."})
            target = os.path.join(DB_ROOT, name)
            if name and os.path.isdir(target):
                push_undo_step(f"Drop database '{name}'", "db", name)
                shutil.rmtree(target, ignore_errors=True)
                return self._send_json({"ok": True})
            return self._send_json({"ok": False, "error": "Database not found."})

        if path == "/api/schema/rename-table":
            return self._send_json(rename_table(db, body.get("old_table", ""), body.get("new_table", ""), user, role))

        if path == "/api/schema/link-fk":
            return self._send_json(link_tables_fk(
                db,
                body.get("child_table", ""),
                body.get("child_col", ""),
                body.get("parent_table", ""),
                body.get("parent_col", ""),
                user, role
            ))

        if path == "/api/schema/edit-fk":
            return self._send_json(edit_table_fk(
                db,
                body.get("old_child_table", ""),
                body.get("old_child_col", ""),
                body.get("child_table", ""),
                body.get("child_col", ""),
                body.get("parent_table", ""),
                body.get("parent_col", ""),
                user, role
            ))

        if path == "/api/schema/unlink-fk":
            return self._send_json(unlink_table_fk(
                db,
                body.get("child_table", ""),
                body.get("child_col", ""),
                user, role
            ))

        if path == "/api/schema/edit-column":
            return self._send_json(edit_table_column(
                db,
                body.get("table_name", ""),
                body.get("old_name", ""),
                body.get("new_name", ""),
                body.get("new_type", "str"),
                body.get("is_pk", False),
                body.get("is_nn", False),
                body.get("is_uq", False),
                user, role
            ))

        if path == "/api/schema/drop-column":
            return self._send_json(drop_table_column(
                db,
                body.get("table_name", ""),
                body.get("col_name", ""),
                user, role
            ))

        if path == "/api/sql":
            sql = (body.get("sql") or "").strip()
            if db and _is_mutating_sql(sql) and role != "GUEST":
                short_lbl = sql.splitlines()[0][:48]
                push_undo_step(f"SQL: {short_lbl}", "db", db)
            if "\n" in sql or sql.count(";") > 1:
                out, rc, ms = run_sql_script(db, sql, user, role)
            else:
                out, rc, ms = run_sql(db, sql, user, role)
            return self._send_json({"ok": rc == 0, "output": out, "rc": rc, "ms": ms})

        if path == "/api/script":
            script = body.get("script") or ""
            if db and _is_mutating_sql(script) and role != "GUEST":
                push_undo_step("SQL Script / Transaction", "db", db)
            out, rc, ms = run_sql_script(db, script, user, role)
            return self._send_json({"ok": rc == 0, "output": out, "rc": rc, "ms": ms})

        if path == "/api/enterprise/drop-index":
            if role == "GUEST":
                return self._send_json({"ok": False, "error": "Permission denied for GUEST."})
            idx_name = os.path.basename(body.get("name") or "")
            idx_path = os.path.join(DB_ROOT, db, idx_name + ".idx")
            if os.path.exists(idx_path):
                push_undo_step(f"Drop index '{idx_name}'", "db", db)
                os.remove(idx_path)
                append_wal(db, user, role, f"DROP INDEX {idx_name}")
                return self._send_json({"ok": True, "message": f"Dropped index '{idx_name}'."})
            return self._send_json({"ok": False, "error": "Index file not found."})

        if path == "/api/enterprise/drop-vt":
            if role == "GUEST":
                return self._send_json({"ok": False, "error": "Permission denied for GUEST."})
            kind = body.get("kind")
            name = os.path.basename(body.get("name") or "")
            push_undo_step(f"Drop {kind} '{name}'", "db", db)
            dbp = os.path.join(DB_ROOT, db)
            exts = (".view",) if kind == "view" else (".trg", ".trigger")
            for ext in exts:
                fp = os.path.join(dbp, name + ext)
                if os.path.exists(fp):
                    os.remove(fp)
            if kind == "view":
                run_sql(db, f"DROP VIEW {name}", user, role)
            else:
                run_sql(db, f"DROP TRIGGER {name}", user, role)
            return self._send_json({"ok": True, "message": f"Dropped {kind} '{name}'."})

        if path == "/api/users/save":
            return self._send_json(upsert_rbac_user(
                body.get("username", ""),
                body.get("password", ""),
                body.get("role", "GUEST"),
                user, role
            ))

        if path == "/api/users/delete":
            return self._send_json(delete_rbac_user(body.get("username", ""), user, role))

        if path == "/api/csv/import":
            if role == "GUEST":
                return self._send_json({"ok": False, "error": "Permission denied for GUEST."})
            tbl = (body.get("table") or "").strip()
            csv_txt = body.get("csv") or ""
            push_undo_step(f"Import CSV into '{tbl}'", "db", db)
            schema = parse_db_schema(db)
            cols = schema["tables"].get(tbl, {}).get("columns", [])
            lines = [l.strip() for l in csv_txt.splitlines() if l.strip()]
            if len(lines) > 1 and cols and lines[0].split(",")[0].strip().strip('"') == cols[0]["name"]:
                lines = lines[1:]
            inserted = 0
            logs = []
            for l in lines:
                raw_vals = [x.strip().strip('"') for x in l.split(",")]
                fvals = []
                for i, v in enumerate(raw_vals):
                    ct = cols[i]["type"] if i < len(cols) else "str"
                    fvals.append(v if ct in ("int", "float") else f"'{v}'")
                out, rc, _ = run_sql(db, f"INSERT INTO {tbl} VALUES ({', '.join(fvals)})", user, role)
                if rc == 0:
                    inserted += 1
                logs.append(out)
            return self._send_json({"ok": True, "inserted": inserted, "output": "\n".join(logs[-10:])})

        if path == "/api/erd/export":
            sc = parse_db_schema(db)
            lines = [f"=== ERD DIAGRAM FOR DATABASE: {db} ==="]
            for t, info in sc["tables"].items():
                lines.append(f"\n[{t.upper()}]")
                for c in info["columns"]:
                    tag = "PK" if c["pk"] else ("FK" if c["fk"] else "  ")
                    lines.append(f"  {tag}  {c['name']} ({c['type']})")
            lines.append("\n=== RELATIONSHIPS ===")
            for r in sc["relations"]:
                lines.append(f"  {r['from_table']}.{r['from_col']}  (∞) ---> (1)  {r['to_table']}.{r['to_col']}")
            out_path = os.path.join(DB_ROOT, db, "schema_erd.txt")
            with open(out_path, "w", encoding="utf-8") as f:
                f.write("\n".join(lines) + "\n")
            return self._send_json({"ok": True, "message": f"Saved ERD to {out_path}"})

        if path == "/api/backups/create":
            ts = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
            name = f"{db}_{ts}.tar.gz"
            arch = os.path.join(BACKUP_DIR, name)
            with tarfile.open(arch, "w:gz") as tar:
                tar.add(os.path.join(DB_ROOT, db), arcname=db)
            sha = hashlib.sha256(open(arch, "rb").read()).hexdigest()
            with open(arch + ".sha256", "w") as f:
                f.write(f"{sha}  {name}\n")
            return self._send_json({"ok": True, "name": name, "sha256": sha})

        if path == "/api/backups/restore":
            name = os.path.basename(body.get("name") or "")
            arch = os.path.join(BACKUP_DIR, name)
            if not os.path.exists(arch):
                return self._send_json({"ok": False, "message": "Backup archive not found."})
            push_undo_step(f"Restore backup '{name}'", "all_dbs")
            with tarfile.open(arch, "r:gz") as tar:
                tar.extractall(DB_ROOT)
            return self._send_json({"ok": True, "message": f"Restored '{name}' successfully."})

        if path == "/api/backups/delete":
            if role != "ADMIN":
                return self._send_json({"ok": False, "error": "Permission Denied: Only ADMIN can delete backups."})
            name = os.path.basename(body.get("name") or "")
            arch = os.path.join(BACKUP_DIR, name)
            if os.path.exists(arch):
                os.remove(arch)
            if os.path.exists(arch + ".sha256"):
                os.remove(arch + ".sha256")
            return self._send_json({"ok": True, "message": f"Deleted backup '{name}'."})

        if path == "/api/qa":
            parts = []
            run_tests_sh = os.path.join(SCRIPT_DIR, "tests", "run_tests.sh")
            ok_all = True
            if os.path.exists(run_tests_sh):
                p = subprocess.run([run_tests_sh], cwd=SCRIPT_DIR, capture_output=True, text=True)
                parts.append(strip_ansi((p.stdout or "") + (p.stderr or "")).strip())
                if p.returncode != 0:
                    ok_all = False
            p2 = subprocess.run([sys.executable, __file__, "--test"], cwd=SCRIPT_DIR, capture_output=True, text=True)
            parts.append("\n" + strip_ansi((p2.stdout or "") + (p2.stderr or "")).strip())
            if p2.returncode != 0:
                ok_all = False
            return self._send_json({"ok": ok_all, "output": "\n".join(parts)})

        if path == "/api/shutdown":
            if os.environ.get("BASHQL_PUBLIC_DEMO") == "1":
                return self._send_json({"ok": False, "error": "Shutdown disabled in public demo"}, 403)
            self._send_json({"ok": True})
            os._exit(0)

        self._send_json({"error": "Unknown endpoint"}, 404)

def find_free_port(preferred=8765):
    for port in range(preferred, preferred + 20):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            if s.connect_ex(("127.0.0.1", port)) != 0:
                return port
    return 0

if __name__ == "__main__":
    ensure_auth_seeded(force_defaults=True)
    host = os.environ.get("BASHQL_HOST", "127.0.0.1")
    port = int(os.environ.get("PORT") or os.environ.get("BASHQL_PORT") or find_free_port(8765))
    server = ThreadingHTTPServer((host, port), BashQLHandler)
    print(f"BashQL Studio v3.3 running at http://127.0.0.1:{port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        os._exit(0)
