# ⚡ BashQL Studio v3.3 — Enterprise Relational DBMS

**Repository:** https://github.com/AhmedEzzeldi/BashQL

![POSIX Bash](https://img.shields.io/badge/Engine-POSIX%20Bash%204%2B-4EAA25?style=for-the-badge&logo=gnu-bash&logoColor=white)
![Python 3](https://img.shields.io/badge/Studio%20Backend-Python%203.8%2B-3776AB?style=for-the-badge&logo=python&logoColor=white)
![SQL Engine](https://img.shields.io/badge/SQL-DDL%20%7C%20DML%20%7C%20JOIN%20%7C%20ACID-0284C7?style=for-the-badge)
![Security](https://img.shields.io/badge/Auth-Salted%20SHA--256%20RBAC-D97706?style=for-the-badge)
![QA Status](https://img.shields.io/badge/Automated%20Tests-36%2F36%20Passing-10B981?style=for-the-badge)

**BashQL Studio v3.3** is a full-stack Relational Database Management System (RDBMS) built from the ground up around a **12-module POSIX Bash Shell Script Engine (`dbms.sh` + `modules/*.sh`)** paired with a zero-dependency **Enterprise Web Studio (`gui_app.py`)**. It combines structured flat-file storage persistence with strict Primary/Foreign Key referential integrity, ACID transaction rollbacks, `EXPLAIN` query planning, salted SHA-256 Role-Based Access Control (RBAC), 30-step snapshot Undo/Redo, and an interactive visual engineering workspace.

---

## 📑 Table of Contents
1. [System Architecture](#-system-architecture)
2. [Complete Repository & Module Structure](#-complete-repository--module-structure)
3. [Storage Engine & Flat-File Internals](#-storage-engine--flat-file-internals)
4. [Full-Stack Studio Features & Role-Based Dashboards](#-full-stack-studio-features--role-based-dashboards)
5. [Supported SQL Grammar & Command Reference](#-supported-sql-grammar--command-reference)
6. [Referential Integrity, Key Guards & Undo/Redo Engine](#-referential-integrity-key-guards--undoredo-engine)
7. [Security & RBAC Permission Matrix](#-security--rbac-permission-matrix)
8. [Installation & Dual-Mode Usage (Web GUI + Bash CLI)](#-installation--dual-mode-usage-web-gui--bash-cli)
9. [Middleware REST API Reference](#-middleware-rest-api-reference)
10. [Automated Quality Assurance Suite (36 Tests)](#-automated-quality-assurance-suite-36-tests)
11. [Author](#-author)

---

## 🏛️ System Architecture

BashQL Studio follows a clean four-tier decoupled architecture separating the visual client, the integrity & state middleware, the modular POSIX Bash SQL execution engine, and the persistent flat-file storage layer:

```text
+-------------------------------------------------------------------------+
|  Tier 1: Presentation Layer (HTML5 / CSS3 / Vanilla JS SPA)             |
|  - Role-Tailored Dashboards (ADMIN / DEVELOPER / GUEST)                 |
|  - Visual Schema Designer, Oracle-Style ERD, Data Grid & SQL IDE        |
+------------------------------------+------------------------------------+
                                     | REST JSON API (HTTP / localhost)
+------------------------------------v------------------------------------+
|  Tier 2: Middleware & Integrity Layer (gui_app.py)                      |
|  - Pre-Execution FK Referential Integrity & PK Drop Protection Guards   |
|  - Multi-Column UPDATE Decomposer & SQL Script Preprocessor             |
|  - 30-Step Filesystem Snapshot Undo/Redo Stack (Ctrl+Z / Ctrl+Y)        |
|  - Salted SHA-256 RBAC Authentication & Session Role Enforcement        |
+------------------------------------+------------------------------------+
                                     | Subprocess & SQL Script Bridge
+------------------------------------v------------------------------------+
|  Tier 3: Modular Native Relational Engine (dbms.sh + 12 modules/*.sh)   |
|  - Lexical SQL Parser, DDL/DML Executor, & Type/Constraint Validators   |
|  - Multi-Table JOIN Engine, GROUP BY Aggregations & EXPLAIN Planner     |
|  - ACID Transaction Manager (BEGIN / COMMIT / ROLLBACK)                 |
|  - Write-Ahead Audit Logger (audit.wal), Views, Triggers & Backups      |
+------------------------------------+------------------------------------+
                                     | POSIX File I/O
+------------------------------------v------------------------------------+
|  Tier 4: Persistent Storage Layer (databases/ & backups/)               |
|  - Schema Metadata (.meta) | Pipe-Delimited Records (.data)             |
|  - Secondary Indexes (.idx) | Virtual Views (.view) | Triggers (.trg)   |
|  - Compressed Disaster Recovery Archives (.tar.gz + .sha256)            |
+-------------------------------------------------------------------------+
```

---

## 📁 Complete Repository & Module Structure

The engine is cleanly decomposed into **12 specialized Bash modules** under `modules/`, orchestrated by `dbms.sh` and exposed visually via `gui_app.py`:

```text
BashQL/
├── dbms.sh                      # Main CLI entry point, SQL lexer/dispatcher & module loader
├── gui.sh                       # GUI launcher script (starts server & opens workspace)
├── gui_app.py                   # Full-stack HTTP server, SPA frontend, FK guards & Undo/Redo engine
├── iti_showcase.sql             # End-to-end SQL showcase script (DDL, DML, JOINs, ACID, Views)
├── ITI_DB_showcase_dump.sql     # Exported SQL dump for rapid database provisioning & testing
├── README.md                    # Comprehensive engineering documentation
│
├── modules/                     # 12 Modular POSIX Bash Engine Components
│   ├── auth_rbac.sh             # Salted SHA-256 authentication & ADMIN/DEVELOPER/GUEST RBAC checks
│   ├── db_ops.sh                # Database lifecycle management (CREATE, DROP, USE, SHOW DATABASES)
│   ├── table_ops.sh             # Table DDL engine (CREATE, ALTER, DROP, DESCRIBE, SHOW TABLES)
│   ├── validators.sh            # Strict data-type (int, str, float, bool, date) & PK/NN/UQ checks
│   ├── crud_ops.sh              # Core DML operations (INSERT, SELECT, UPDATE, DELETE)
│   ├── sql_advanced.sh          # Multi-table INNER/LEFT JOINs, GROUP BY, HAVING & aggregations
│   ├── sql_bonus.sh             # Subqueries, set operations, sorting (ORDER BY) & extended predicates
│   ├── enterprise_v4.sh         # Secondary indexes, EXPLAIN query planner, ACID blocks, Views & Triggers
│   ├── erd_schema.sh            # ASCII/Text Entity-Relationship Diagram (ERD) generator
│   ├── backup.sh                # .tar.gz snapshot archival & SHA-256 checksum verification
│   ├── ui.sh                    # Formatted ASCII box-drawing table renderer & CLI color helpers
│   └── v6_polish.sh             # CLI interactive polish, error formatting & edge-case refinements
│
├── tests/
│   └── run_tests.sh             # 26 automated Bash engine unit & integration tests
│
├── databases/                   # Runtime persistent storage (auto-created per database)
└── backups/                     # Runtime .tar.gz archives & .sha256 digests
```

---

## 💾 Storage Engine & Flat-File Internals

Each database is isolated inside its own directory `databases/<db_name>/` using human-readable, structured flat-file artifacts:

| File Pattern | Purpose | Internal Format Example |
| :--- | :--- | :--- |
| **`<table>.meta`** | Column definitions, data types, key constraints, and explicit Foreign Keys | `emp_id\|int\|PK`<br>`full_name\|str\|NOT NULL`<br>`dept_id\|int\|`<br>`FOREIGN KEY (dept_id) REFERENCES departments(dept_id)` |
| **`<table>.data`** | Pipe-delimited (`\|`) tuple records aligned strictly with `.meta` column ordinals | `101\|Ahmed ElAraby\|Lead AI Engineer\|42000\|10`<br>`102\|Sara Mahmoud\|ML Researcher\|36000\|10` |
| **`<table>_<col>.idx`** | Secondary index lookup structure for `O(1)` key resolution | Maps indexed column keys to record offsets |
| **`<view>.view`** | Persisted virtual view query definitions | `SELECT full_name, salary FROM employees` |
| **`<trigger>.trg`** | Automated event-driven SQL hook definitions | `AFTER INSERT ON employees ...` |
| **`audit.wal`** | Chronological Write-Ahead Audit Log tracking every mutating operation | `[2026-12-12 11:45:10] USER=Ahmed ROLE=ADMIN INSERT INTO ...` |
| **`schema_erd.txt`** | Exported text-based Oracle-style Entity-Relationship Diagram | Entities, `PK`/`FK` tags, and `(∞) ---> (1)` cardinality links |

---

## 🖥️ Full-Stack Studio Features & Role-Based Dashboards

### 1. Role-Tailored Workspaces (`ADMIN`, `DEVELOPER`, `GUEST`)
- **Dedicated Guest Read-Only Portal:** Logging in as `guest` automatically hides all database creation, schema editing, row mutation, Undo/Redo, and Admin modules—exposing only schema inspection, Visual ERD exploration, Data Grid filtering, CSV export, and read-only SQL/JOIN querying.
- **Dynamic RBAC User Management:** Administrators can create, edit, or delete users (`ADMIN`, `DEVELOPER`, `GUEST`) with live privilege previews and self-deletion protection.

### 2. Visual Table, Column, PK & Foreign Key Designer
- **No-Code Table Builder:** Create tables visually with live SQL DDL preview (`CREATE TABLE ...`) and automatic Foreign Key linking.
- **Granular Schema Alteration:** Rename tables or columns, safely convert column data types (with existing data validation), toggle `PK` / `NOT NULL` / `UNIQUE` flags, and link, edit, or unlink Foreign Keys.

### 3. Interactive Oracle-Style Visual ERD
- Draggable entity cards displaying table row counts, `🔑 PK` / `🔗 FK` badges, and column types.
- Dynamic SVG orthogonal connectors displaying `(∞ : 1)` cardinality labels that follow cards smoothly during drag operations, plus inline **Edit** and **Unlink** controls and one-click `schema_erd.txt` export.

### 4. Data Grid Browser & Visual Query / JOIN Builder
- Real-time row search filtering with accurate index tracking during `Edit` and `Delete`.
- Type-aware `Insert` and `Edit` forms that automatically format strings/numbers and validate Foreign Keys before saving.
- Point-and-click **Visual Query & JOIN Builder** that auto-detects `ON parent.pk = child.fk` join conditions from schema metadata.

### 5. Enterprise Engine & 1-Click Demo Provisioning
- **1-Click `Company_Demo` Sample Database:** Instantly creates `departments` (3 rows), `employees` (5 rows), and `projects` (3 rows) with two active Foreign Keys and an index on `employees(emp_id)`.
- **Interactive ACID Sandbox:** Queue multiple DML statements inside a `BEGIN;` block and test atomic `COMMIT` vs. `ROLLBACK`.

---

## 📜 Supported SQL Grammar & Command Reference

### Data Definition Language (DDL)
```sql
CREATE DATABASE Company_Demo;
DROP DATABASE Company_Demo;

CREATE TABLE departments (dept_id int PK, dept_name str NOT NULL, budget float);
ALTER TABLE departments ADD COLUMN location str;
ALTER TABLE departments ADD FOREIGN KEY (dept_id) REFERENCES parent_tbl(id);
DESCRIBE departments;
SHOW TABLES;
DROP TABLE departments;
```

### Data Manipulation Language (DML)
```sql
INSERT INTO departments VALUES (10, 'AI & Data Science', 450000);
SELECT dept_id, dept_name FROM departments WHERE budget > 400000 ORDER BY budget DESC;
UPDATE departments SET budget = 500000 WHERE dept_id = 10;
DELETE FROM departments WHERE dept_id = 10;
```

### Multi-Table Joins & Aggregations
```sql
SELECT departments.dept_name, employees.full_name, employees.salary
FROM departments
INNER JOIN employees ON departments.dept_id = employees.dept_id;

SELECT dept_id, COUNT(*), AVG(salary), MAX(salary)
FROM employees
GROUP BY dept_id;
```

### Enterprise Extensions (Indexes, EXPLAIN, ACID, Views & Triggers)
```sql
CREATE INDEX employees(emp_id);
EXPLAIN SELECT * FROM employees WHERE emp_id = 101;   -- Uses O(1) INDEX SCAN

BEGIN;
DELETE FROM employees WHERE emp_id = 105;
ROLLBACK;                                             -- Atomically restores row 105

CREATE VIEW high_earners AS SELECT full_name, salary FROM employees;
SOURCE '/path/to/iti_showcase.sql';
```

---

## 🛡️ Referential Integrity, Key Guards & Undo/Redo Engine

1. **Strict Foreign Key Referential Integrity:**
   - **Link-Time Validation:** Rejects linking a Foreign Key if column data types do not match or if existing child rows contain orphan values not present in the parent column.
   - **DML Enforcement:** Blocks `INSERT` and `UPDATE` operations referencing non-existent parent keys (e.g., `dept_id = 999`) and blocks `DELETE`/`UPDATE` on parent keys actively referenced by child tables.
2. **Primary Key & Foreign Key Drop Protection:**
   - Prevents dropping any `Primary Key` column or any column participating in an active `Foreign Key` (whether parent or child) until the relationship is explicitly unlinked.
3. **Multi-Column `UPDATE` Isolation:**
   - Automatically decomposes multi-column updates (`UPDATE t SET col1 = v1, col2 = v2 WHERE ...`) into clean atomic field assignments so string values are never concatenated or corrupted.
4. **Universal 30-Step Undo / Redo (`Ctrl+Z` / `Ctrl+Y`):**
   - Captures isolated filesystem snapshots before every mutating DDL, DML, FK, database rename, backup restore, or RBAC user action, enabling instant multi-step rollback and redo.

---

## 🔐 Security & RBAC Permission Matrix

All user credentials are stored using **Salted SHA-256 Digests** (`SHA256(salt + password)`). Authorization is enforced both visually in the UI and programmatically on every API and Bash engine call:

| Feature / Operation | `ADMIN` | `DEVELOPER` | `GUEST` |
| :--- | :---: | :---: | :---: |
| Inspect Schemas, Visual ERD & Export `schema_erd.txt` | ✔ | ✔ | ✔ |
| Browse Data Grid, Search Filter & Export CSV | ✔ | ✔ | ✔ |
| Execute Read-Only Queries (`SELECT`, `SHOW`, `DESCRIBE`, `EXPLAIN`) | ✔ | ✔ | ✔ |
| Create / Rename Databases & Load `Company_Demo` | ✔ | ✔ | ✖ |
| Create / Alter / Drop Tables, Columns, PKs & Foreign Keys | ✔ | ✔ | ✖ |
| Insert, Update, Delete Rows & Import CSV Data | ✔ | ✔ | ✖ |
| Create / Drop Indexes, Views, Triggers & ACID Transactions | ✔ | ✔ | ✖ |
| Universal Multi-Step Undo / Redo (`Ctrl+Z` / `Ctrl+Y`) | ✔ | ✔ | ✖ |
| Create & Restore `.tar.gz` Backup Snapshots | ✔ | ✔ | ✖ |
| Drop Databases, Delete Backups & Manage RBAC Users | ✔ | ✖ | ✖ |

---

## 🚀 Installation & Dual-Mode Usage (Web GUI + Bash CLI)

### Prerequisites
- Linux / WSL2 / macOS with **GNU Bash 4.0+** and **Python 3.8+** (standard library only; zero `pip` dependencies required).

### Mode 1: Launch the Full-Stack Web Studio
```bash
git clone https://github.com/ahmedezzeldi/BashQL.git
cd BashQL
chmod +x dbms.sh gui.sh gui_app.py modules/*.sh tests/run_tests.sh
./gui.sh
```
Open **`http://127.0.0.1:8765`** in your browser.

**Default Demo Accounts:**
| Role | Username | Password | Description |
| :--- | :--- | :--- | :--- |
| **Administrator** | `Ahmed` | `ahmed` | Full system access (DDL, DML, RBAC, Backups, QA) |
| **Guest** | `guest` | `ahmed` | Dedicated Read-Only Portal |

### Mode 2: Execute Directly via Native Bash CLI
```bash
# Execute a single SQL statement against a target database
./dbms.sh -d Company_Demo -e "SELECT * FROM departments INNER JOIN employees ON departments.dept_id = employees.dept_id;"

# Run a full SQL showcase script
./dbms.sh -d ITI_Showcase -e "SOURCE 'iti_showcase.sql'"
```

---

## 🔌 Middleware REST API Reference

`gui_app.py` exposes a lightweight JSON REST API on `127.0.0.1:8765`:

| Method | Endpoint | Description |
| :--- | :--- | :--- |
| `POST` | `/api/login` | Authenticates user credentials against salted SHA-256 store and returns role |
| `GET` | `/api/state` | Returns all server databases, table/row counts, and Undo/Redo stack metadata |
| `GET` | `/api/schema?db=<name>` | Parses `.meta`, `.idx`, `.view`, `.trg`, and Foreign Key relations for a database |
| `GET` | `/api/rows?db=<name>&table=<t>` | Fetches structured column definitions and records for a table |
| `POST` | `/api/sql` | Validates FK constraints, records Undo snapshot, and executes SQL on `dbms.sh` |
| `POST` | `/api/script` | Executes multi-statement SQL scripts and ACID `BEGIN/COMMIT/ROLLBACK` blocks |
| `POST` | `/api/schema/link-fk` | Validates types & referential integrity and creates a Foreign Key link |
| `POST` | `/api/schema/unlink-fk` | Removes a Foreign Key constraint cleanly |
| `POST` | `/api/schema/edit-column` | Renames columns, converts types, or toggles `PK` / `NOT NULL` / `UNIQUE` |
| `POST` | `/api/undo` / `/api/redo` | Reverts or re-applies the latest filesystem snapshot on the Undo/Redo stack |
| `POST` | `/api/backups/create` | Creates a `.tar.gz` database archive with a `.sha256` integrity digest |
| `POST` | `/api/qa` | Runs all 26 Bash Engine tests + 10 GUI Integration tests and returns full report |

---

## 🧪 Automated Quality Assurance Suite (36 Tests)

BashQL Studio is verified by **36 automated tests** achieving a **100% pass rate**:

```bash
# 1. Run Core Bash Engine Test Suite (26 Tests)
./tests/run_tests.sh

# 2. Run Full-Stack GUI, FK Integrity & Undo/Redo Integration Suite (10 Tests)
python3 gui_app.py --test
```

**Test Coverage Breakdown:**
- **Bash Engine (`tests/run_tests.sh` — 26 Tests):** Database/table DDL, data type validation, `PK`/`NOT NULL`/`UNIQUE` constraints, CRUD operations, `INNER JOIN`, `GROUP BY` aggregates, index scans, `EXPLAIN` query plans, ACID `ROLLBACK`/`COMMIT`, views, triggers, `audit.wal` logging, and `.tar.gz` SHA-256 backup/restore.
- **Middleware & UI Integration (`gui_app.py --test` — 10 Tests):** Salted SHA-256 login (`ADMIN` & `GUEST`), invalid password rejection, Foreign Key linking, rejection of orphan Foreign Key inserts (`dept_id = 999`), blocking `DROP` on referenced Primary Keys, multi-column `UPDATE` isolation, Foreign Key unlinking, Universal Undo restoration, and ACID transaction rollback preservation.

---

## 👨‍💻 Author

**Ahmed Ezz Eldin ElAraby** — Software & AI Engineer  
- GitHub: [@ahmedezzeldi](https://github.com/ahmedezzeldi)