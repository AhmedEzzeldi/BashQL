# 🗄️ BashQL (v3.0 Enterprise Edition)

A modular, zero-dependency **Relational Database Management System (RDBMS)** engineered in **100% Pure Bash** (`bash`, `awk`, `sed`, `grep`, `sort`, `tar`, `sha256sum`, `flock`).

Built with a full **SQL Query Engine**, **ACID Transaction Manager**, **Secondary Indexing & `EXPLAIN` Planner**, **Role-Based Access Control (RBAC)** with salted `SHA-256` authentication, **Write-Ahead Audit Logging (`audit.wal`)**, **Triggers**, **Views**, and a **26-Test Automated Verification Suite**.

---

## ✨ Key Features

* **Full SQL Engine (DDL & DML):** `CREATE/DROP/SHOW DATABASE`, `CREATE/DROP/DESCRIBE/ALTER TABLE ADD COLUMN ... DEFAULT`, `INSERT`, `UPDATE`, `DELETE`, and `SELECT`.
* **Relational Constraints & Joins:** `PRIMARY KEY`, `FOREIGN KEY` referential integrity, `UNIQUE`, `AUTO_INCREMENT`, `INNER JOIN`, and `LEFT JOIN` with `NULL` padding.
* **Analytical & Filtering Queries:** `GROUP BY`, `COUNT`, `SUM`, `AVG`, `MIN`, `MAX`, `DISTINCT`, `ORDER BY [ASC|DESC]`, `LIMIT`, and extended `WHERE` predicates (`LIKE`, `NOT LIKE`, `IN`, `NOT IN`, `BETWEEN ... AND ...`).
* **ACID Transactions & Concurrency:** Isolated transaction workspaces (`BEGIN`, `COMMIT`, `ROLLBACK`) and file-descriptor locking (`flock`) for safe headless CLI concurrency.
* **Indexing & `EXPLAIN` Planner:** Persistent secondary indexes (`CREATE INDEX table(col)`) enabling `INDEX SCAN (O(log N) lookup)` detection via `EXPLAIN SELECT ...`.
* **Automation & Views:** Event-driven `AFTER INSERT` / `AFTER DELETE` triggers (`CREATE TRIGGER`) and dynamic saved views (`CREATE VIEW`).
* **Security & Disaster Recovery:** Salted `SHA-256` user authentication (`CREATE USER ... IDENTIFIED BY ... ROLE ...`), `RBAC` (`ADMIN`, `DEVELOPER`, `GUEST`), `audit.wal` security logging, `.tar.gz` + `SHA-256` snapshots, `CSV` I/O, and `DUMP DATABASE TO` / `SOURCE`.

---

## 🏗️ Modular Architecture (12 Modules + Entry Point)

```text
BashQL/
├── dbms.sh                     # Main entry point (Interactive Readline Shell & Headless -d / -e CLI)
├── modules/
│   ├── ui.sh                   # ANSI terminal styling, dynamic ASCII table renderer & interactive menus
│   ├── validators.sh           # Regex type validators (int, float, str, email, date, bool) & WAL logger
│   ├── auth_rbac.sh            # Role-Based Access Control (ADMIN, DEVELOPER, GUEST) & session guard
│   ├── db_ops.sh               # Database lifecycle management (CREATE, USE, DROP, SHOW)
│   ├── backup.sh               # Compressed .tar.gz snapshots with SHA-256 checksum verification
│   ├── erd_schema.sh           # ASCII Entity-Relationship Diagram (ERD) generator
│   ├── table_ops.sh            # Interactive table DDL & .meta schema catalog management
│   ├── crud_ops.sh             # Interactive CRUD operations, PK uniqueness & FK referential integrity
│   ├── sql_bonus.sh            # Core SQL Parser/Dispatcher (DDL, DML, ALTER TABLE, JOIN, Aggregates)
│   ├── sql_advanced.sh         # GROUP BY, DISTINCT, ORDER BY, LIMIT, DUMP/SOURCE & Triggers
│   ├── enterprise_v4.sh        # ACID Transactions, Column Indexing, EXPLAIN Planner, CSV I/O & Views
│   └── v6_polish.sh            # LIKE/IN/BETWEEN evaluator, salted SHA-256 Auth & Readline history
└── tests/
    └── run_tests.sh            # Automated 26-test verification suite (26 PASSED | 0 FAILED)
```

---

## 🚀 Quick Start

### 1. Run the Automated Test Suite (`26/26 Passing`)
```bash
chmod +x dbms.sh tests/run_tests.sh
./tests/run_tests.sh
```

### 2. Launch Interactive Mode (with Readline Arrow History)
```bash
./dbms.sh
```

### 3. Headless Automation Mode (`-d` Database, `-e` Execute SQL)
```bash
./dbms.sh -d ITI_DB -e "SELECT dept, COUNT(*), AVG(salary) FROM employees GROUP BY dept"
```

---

## 🔐 RBAC Permissions Matrix

| Role | `SELECT` / `SHOW` / `EXPLAIN` | `INSERT` / `UPDATE` / `DELETE` | `CREATE` / `ALTER` / `INDEX` / `VIEW` | `DROP` / `CREATE USER` / `RESTORE` |
| :--- | :---: | :---: | :---: | :---: |
| **ADMIN** | ✅ | ✅ | ✅ | ✅ |
| **DEVELOPER** | ✅ | ✅ | ✅ | ❌ |
| **GUEST** | ✅ | ❌ | ❌ | ❌ |

---

## 🧪 Automated Test Coverage (`26/26 Passing`)

1. Bash syntax verification across `dbms.sh` and all 12 modules
2. `CREATE TABLE` with `PRIMARY KEY` metadata persistence
3. `CREATE TABLE` with `FOREIGN KEY` constraints
4. `INSERT` referential integrity enforcement
5. `PRIMARY KEY` duplicate rejection
6. SQL aggregate calculation (`AVG`)
7. `LEFT JOIN` with `NULL` padding for unmatched rows
8. `ALTER TABLE ADD COLUMN` with `DEFAULT` value backfill
9. RBAC guard blocking unauthorized `GUEST` `DROP TABLE`
10. Write-Ahead Audit Log (`audit.wal`) security violation recording
11. Full database `.tar.gz` backup with `SHA-256` checksum
12. Disaster recovery restoration with all rows intact
13. Transaction atomicity (`ROLLBACK` reverting uncommitted `INSERT`)
14. Transaction durability (`COMMIT` persisting new row)
15. Column indexing & `EXPLAIN` planner (`INDEX SCAN` detection)
16. `CSV` export & import roundtrip with schema validation
17. Saved `VIEW` creation and dynamic query execution
18. Headless CLI execution (`-d` / `-e`) with `flock` concurrency locking
19. `ORDER BY DESC` and `LIMIT` query execution
20. `GROUP BY` multi-group `COUNT` & `AVG` aggregation
21. `AUTO_INCREMENT` sequence & `UNIQUE` constraint enforcement
22. `DUMP DATABASE` & `SOURCE` SQL script restoration
23. Database `TRIGGER` execution (`AFTER INSERT` automation)
24. Extended `WHERE` operators (`LIKE`, `IN`, `BETWEEN`)
25. Interactive SQL shell `readline` & command history support
26. RBAC salted `SHA-256` password authentication & user management

---

## 👤 Author
**Ahmed Ezz Eldin ElAraby** — Information Technology Institute (ITI), Open Source Track (Intake 47)  
Repository: [github.com/AhmedEzzeldi/BashQL](https://github.com/AhmedEzzeldi/BashQL)
