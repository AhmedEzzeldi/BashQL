#!/usr/bin/env bash
set -u

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

PASS_COUNT=0
FAIL_COUNT=0

GREEN='\033[0;32m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

assert_pass() {
    local label="$1"
    local status="$2"
    if [[ "$status" -eq 0 ]]; then
        echo -e "${GREEN}[PASS]${NC} $label"
        ((PASS_COUNT++))
    else
        echo -e "${RED}[FAIL]${NC} $label"
        ((FAIL_COUNT++))
    fi
}

echo -e "${CYAN}=== Bash-Shell-Script-DBMS v3.0 Automated Test Suite ===${NC}"

# 1. Static Syntax Check across all scripts
bash -n dbms.sh modules/*.sh
assert_pass "1. Bash syntax check (dbms.sh + all modules)" $?

# Load all modules cleanly
for mod in modules/*.sh; do
    # shellcheck disable=SC1090
    source "$mod"
done

# Isolated test workspace
TEST_WS="/tmp/bash_dbms_test_$$"
mkdir -p "$TEST_WS/test_corp" "$TEST_WS/backups"
trap 'rm -rf "$TEST_WS"' EXIT

export CURRENT_DB="test_corp"
export CURRENT_DB_PATH="$TEST_WS/test_corp"
export BACKUP_DIR="$TEST_WS/backups"
export ACTIVE_USER="Ahmed"
export ACTIVE_ROLE="ADMIN"
export ACTIVE_PERMS="ALL"

# 2. DDL: Create parent & child tables via SQL
_execute_sql_statement "CREATE TABLE departments (id int PK, name str)" >/dev/null 2>&1
[[ -f "$CURRENT_DB_PATH/departments.meta" ]]
assert_pass "2. SQL CREATE TABLE (departments with PK)" $?

_execute_sql_statement "CREATE TABLE employees (id int PK, name str, salary float, dept_id int FK departments.id)" >/dev/null 2>&1
[[ -f "$CURRENT_DB_PATH/employees.meta" ]]
assert_pass "3. SQL CREATE TABLE (employees with FK -> departments.id)" $?

# 3. DML: Insert valid rows & test FK rejection
_execute_sql_statement "INSERT INTO departments VALUES (10, 'Engineering')" >/dev/null 2>&1
_execute_sql_statement "INSERT INTO departments VALUES (20, 'Security')" >/dev/null 2>&1
_execute_sql_statement "INSERT INTO employees VALUES (1, 'Ahmed', 15000, 10)" >/dev/null 2>&1
_execute_sql_statement "INSERT INTO employees VALUES (2, 'Omar', 12000, 10)" >/dev/null 2>&1
_execute_sql_statement "INSERT INTO employees VALUES (3, 'Sara', 18000, 999)" >/dev/null 2>&1
rows_emp=$(wc -l < "$CURRENT_DB_PATH/employees.data" 2>/dev/null || echo 0)
[[ "$rows_emp" -eq 2 ]]
assert_pass "4. SQL INSERT & Foreign Key constraint enforcement" $?

# 4. Primary Key uniqueness enforcement
_execute_sql_statement "INSERT INTO employees VALUES (1, 'Duplicate', 9000, 10)" >/dev/null 2>&1
rows_emp_after=$(wc -l < "$CURRENT_DB_PATH/employees.data" 2>/dev/null || echo 0)
[[ "$rows_emp_after" -eq 2 ]]
assert_pass "5. Primary Key duplicate rejection" $?

# 5. Aggregate Functions (AVG & COUNT)
avg_out=$(_execute_sql_statement "SELECT AVG(salary) FROM employees" 2>&1)
[[ "$avg_out" == *"13500.00"* ]]
assert_pass "6. SQL Aggregate AVG(salary) calculation (13500.00)" $?

# 6. LEFT JOIN query
join_out=$(_execute_sql_statement "SELECT * FROM departments LEFT JOIN employees ON departments.id = employees.dept_id" 2>&1)
[[ "$join_out" == *"Security"* && "$join_out" == *"NULL"* ]]
assert_pass "7. SQL LEFT JOIN with NULL padding for unmatched rows" $?

# 7. ALTER TABLE ADD COLUMN with DEFAULT
_execute_sql_statement "ALTER TABLE employees ADD COLUMN bonus int DEFAULT 500" >/dev/null 2>&1
grep -q "|500$" "$CURRENT_DB_PATH/employees.data" 2>/dev/null
assert_pass "8. SQL ALTER TABLE ADD COLUMN with DEFAULT value backfill" $?

# 8. RBAC Security: Switch to guest (read-only) and attempt DROP TABLE
export ACTIVE_USER="guest"
export ACTIVE_ROLE="GUEST"
export ACTIVE_PERMS="SELECT,SQL_MODE"
_execute_sql_statement "DROP TABLE employees" >/dev/null 2>&1
[[ -f "$CURRENT_DB_PATH/employees.meta" ]]
assert_pass "9. RBAC Guard: guest blocked from DROP TABLE" $?

# 9. Audit Log verification
export ACTIVE_USER="Ahmed"
export ACTIVE_ROLE="ADMIN"
export ACTIVE_PERMS="ALL"
grep -q "ACCESS_DENIED" "$CURRENT_DB_PATH/audit.wal" 2>/dev/null
assert_pass "10. Write-Ahead Audit Log (WAL) recorded security violation" $?

# 10. Backup & Disaster Recovery
backup_database >/dev/null 2>&1
archive_file=$(find "$BACKUP_DIR" -name "*.tar.gz" | head -n 1)
[[ -n "$archive_file" && -f "${archive_file}.sha256" ]]
assert_pass "11. Full Database Backup (.tar.gz + SHA-256 checksum)" $?

# Simulate disaster: wipe table data, then restore
rm -rf "$CURRENT_DB_PATH"
printf "1\n" | restore_database >/dev/null 2>&1
[[ -f "$CURRENT_DB_PATH/employees.data" && $(wc -l < "$CURRENT_DB_PATH/employees.data") -eq 2 ]]
assert_pass "12. Disaster Recovery: Database restored with all rows intact" $?

# 11. Transactions: BEGIN + INSERT + ROLLBACK
_execute_sql_statement "BEGIN" >/dev/null 2>&1
_execute_sql_statement "INSERT INTO departments VALUES (99, 'TempDept')" >/dev/null 2>&1
_execute_sql_statement "ROLLBACK" >/dev/null 2>&1
dept_cnt=$(wc -l < "$CURRENT_DB_PATH/departments.data")
[[ "$dept_cnt" -eq 2 ]]
assert_pass "13. Transaction ATOMICITY: ROLLBACK reverted uncommitted INSERT" $?

# 12. Transactions: BEGIN + INSERT + COMMIT
_execute_sql_statement "BEGIN" >/dev/null 2>&1
_execute_sql_statement "INSERT INTO departments VALUES (30, 'Cloud')" >/dev/null 2>&1
_execute_sql_statement "COMMIT" >/dev/null 2>&1
dept_cnt_commit=$(wc -l < "$CURRENT_DB_PATH/departments.data")
[[ "$dept_cnt_commit" -eq 3 ]]
assert_pass "14. Transaction COMMIT persisted new row" $?

# 13. Indexing & EXPLAIN Query Planner
_execute_sql_statement "CREATE INDEX employees(dept_id)" >/dev/null 2>&1
exp_out=$(_execute_sql_statement "EXPLAIN SELECT * FROM employees WHERE dept_id = 10" 2>&1)
[[ -f "$CURRENT_DB_PATH/employees_dept_id.idx" && "$exp_out" == *"INDEX SCAN"* ]]
assert_pass "15. Indexing & EXPLAIN Planner (INDEX SCAN detected)" $?

# 14. CSV Export & Import Roundtrip
csv_path="$TEST_WS/departments_export.csv"
_execute_sql_statement "EXPORT departments TO '$csv_path'" >/dev/null 2>&1
_execute_sql_statement "CREATE TABLE dept_clone (id int PK, name str)" >/dev/null 2>&1
_execute_sql_statement "IMPORT dept_clone FROM '$csv_path'" >/dev/null 2>&1
clone_cnt=$(wc -l < "$CURRENT_DB_PATH/dept_clone.data" 2>/dev/null || echo 0)
[[ "$clone_cnt" -eq 3 ]]
assert_pass "16. CSV EXPORT & IMPORT roundtrip with schema validation" $?

# 15. Saved Views (CREATE VIEW + SELECT FROM VIEW)
_execute_sql_statement "CREATE VIEW high_earners AS SELECT name, salary FROM employees WHERE salary > 13000" >/dev/null 2>&1
view_out=$(_execute_sql_statement "SELECT * FROM high_earners" 2>&1)
[[ "$view_out" == *"Ahmed"* && "$view_out" != *"Omar"* ]]
assert_pass "17. Saved Views (CREATE VIEW & dynamic query execution)" $?

# 16. Headless CLI Mode (-d / -e) with flock concurrency lock
mkdir -p "$PROJECT_ROOT/databases/cli_probe_db"
cp -f "$CURRENT_DB_PATH/departments.meta" "$PROJECT_ROOT/databases/cli_probe_db/"
cp -f "$CURRENT_DB_PATH/departments.data" "$PROJECT_ROOT/databases/cli_probe_db/"
cli_out=$(./dbms.sh -d cli_probe_db -e "SELECT * FROM departments;" 2>&1)
rm -rf "$PROJECT_ROOT/databases/cli_probe_db"
[[ "$cli_out" == *"Engineering"* && "$cli_out" == *"Cloud"* ]]
assert_pass "18. Headless CLI Execution (-d / -e) with flock locking" $?

# 17. SELECT DISTINCT, ORDER BY DESC, and LIMIT
ord_out=$(_execute_sql_statement "SELECT name, salary FROM employees ORDER BY salary DESC LIMIT 1" 2>&1)
[[ "$ord_out" == *"Ahmed"* && "$ord_out" != *"Omar"* ]]
assert_pass "19. SQL ORDER BY DESC & LIMIT query execution" $?

# 18. GROUP BY Aggregation
grp_out=$(_execute_sql_statement "SELECT dept_id, COUNT(*), AVG(salary) FROM employees GROUP BY dept_id" 2>&1)
[[ "$grp_out" == *"10"* && "$grp_out" == *"13500.00"* ]]
assert_pass "20. SQL GROUP BY aggregation (COUNT & AVG per group)" $?

# 19. AUTO_INCREMENT & UNIQUE constraints
_execute_sql_statement "CREATE TABLE accounts (id int PK AUTO_INCREMENT, email email UNIQUE)" >/dev/null 2>&1
_execute_sql_statement "INSERT INTO accounts VALUES (AUTO, 'a@iti.eg')" >/dev/null 2>&1
_execute_sql_statement "INSERT INTO accounts VALUES (AUTO, 'b@iti.eg')" >/dev/null 2>&1
_execute_sql_statement "INSERT INTO accounts VALUES (AUTO, 'a@iti.eg')" >/dev/null 2>&1
acc_cnt=$(wc -l < "$CURRENT_DB_PATH/accounts.data" 2>/dev/null || echo 0)
grep -q "^2|b@iti.eg$" "$CURRENT_DB_PATH/accounts.data" 2>/dev/null && [[ "$acc_cnt" -eq 2 ]]
assert_pass "21. AUTO_INCREMENT sequence & UNIQUE constraint enforcement" $?

# 20. SQL Database DUMP & SOURCE roundtrip
dump_file="$TEST_WS/full_dump.sql"
_execute_sql_statement "DUMP DATABASE TO '$dump_file'" >/dev/null 2>&1
rm -f "$CURRENT_DB_PATH/accounts.meta" "$CURRENT_DB_PATH/accounts.data"
_execute_sql_statement "SOURCE '$dump_file'" >/dev/null 2>&1
[[ -f "$CURRENT_DB_PATH/accounts.meta" && $(wc -l < "$CURRENT_DB_PATH/accounts.data") -eq 2 ]]
assert_pass "22. SQL DUMP DATABASE & SOURCE script restoration" $?

# 21. Database Triggers (AFTER INSERT)
_execute_sql_statement "CREATE TABLE event_log (id int PK AUTO_INCREMENT, msg str)" >/dev/null 2>&1
_execute_sql_statement "CREATE TRIGGER trg_acc AFTER INSERT ON accounts DO INSERT INTO event_log VALUES (AUTO, 'NEW_ACCOUNT')" >/dev/null 2>&1
_execute_sql_statement "INSERT INTO accounts VALUES (AUTO, 'c@iti.eg')" >/dev/null 2>&1
trg_cnt=$(wc -l < "$CURRENT_DB_PATH/event_log.data" 2>/dev/null || echo 0)
[[ "$trg_cnt" -eq 1 ]]
assert_pass "23. Database TRIGGER execution (AFTER INSERT automation)" $?

# 24. Extended WHERE Operators (LIKE, IN, BETWEEN)
like_out=$(_execute_sql_statement "SELECT name FROM employees WHERE name LIKE 'Ahm%'" 2>&1)
in_out=$(_execute_sql_statement "SELECT name FROM employees WHERE dept_id IN (10, 99)" 2>&1)
btw_out=$(_execute_sql_statement "SELECT name FROM employees WHERE salary BETWEEN 11000 AND 13000" 2>&1)
[[ "$like_out" == *"Ahmed"* && "$in_out" == *"Omar"* && "$btw_out" == *"Omar"* && "$btw_out" != *"Ahmed"* ]]
assert_pass "24. SQL Extended WHERE operators (LIKE, IN, BETWEEN)" $?

# 25. Interactive SQL Readline History helper
rl_out=$(printf "SELECT 1\n" | _sql_shell_readline "SQL> ")
[[ "$rl_out" == "SELECT 1" ]]
assert_pass "25. Interactive SQL Shell Readline & History support" $?

# 26. RBAC SHA-256 Password Hashing & User Creation
_execute_sql_statement "CREATE USER sara IDENTIFIED BY 'S@ra2026' ROLE DEVELOPER" >/dev/null 2>&1
_verify_user_password "sara" "S@ra2026" && ! _verify_user_password "sara" "WrongPass"
assert_pass "26. RBAC SHA-256 Password Authentication & User Management" $?

echo -e "${CYAN}--------------------------------------------------------${NC}"
echo -e "Summary: ${GREEN}${PASS_COUNT} PASSED${NC} | ${RED}${FAIL_COUNT} FAILED${NC}"
[[ "$FAIL_COUNT" -eq 0 ]]

# Re-open test suite before final exit by replacing final lines

# Re-open test suite before final exit by replacing final lines
