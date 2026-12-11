#!/usr/bin/env bash

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DB_ROOT="$BASE_DIR/databases"
MODULES_DIR="$BASE_DIR/modules"
AUTH_FILE="$BASE_DIR/.auth"

mkdir -p "$DB_ROOT"

source "$MODULES_DIR/ui.sh"
source "$MODULES_DIR/auth_rbac.sh"
source "$MODULES_DIR/validators.sh"
source "$MODULES_DIR/db_ops.sh"
source "$MODULES_DIR/table_ops.sh"
source "$MODULES_DIR/crud_ops.sh"
source "$MODULES_DIR/sql_bonus.sh"
source "$MODULES_DIR/backup.sh"
source "$MODULES_DIR/erd_schema.sh"
source "$MODULES_DIR/sql_advanced.sh"
source "$MODULES_DIR/enterprise_v4.sh"
source "$MODULES_DIR/v6_polish.sh"

if [[ $# -gt 0 ]]; then
    _cli_entrypoint "$@"
    exit $?
fi

ACTIVE_USER=""
ACTIVE_ROLE=""
ACTIVE_PERMS=""
CURRENT_DB=""
CURRENT_DB_PATH=""

_guard() {
    local perm="$1"
    local fn="$2"
    if check_permission "$perm"; then
        "$fn"
    else
        pause_screen
    fi
}

database_menu() {
    while true; do
        print_header "Connected DB: [$CURRENT_DB]"
        echo -e "  ${CYAN}1.${NC}  Create Table"
        echo -e "  ${CYAN}2.${NC}  List Tables"
        echo -e "  ${CYAN}3.${NC}  Alter Table (Rename / Modify Type / Add)"
        echo -e "  ${CYAN}4.${NC}  Drop Table"
        echo -e "  ${CYAN}5.${NC}  Insert into Table"
        echo -e "  ${CYAN}6.${NC}  Select From Table"
        echo -e "  ${CYAN}7.${NC}  Delete From Table"
        echo -e "  ${CYAN}8.${NC}  Update Table"
        echo -e "  ${GREEN}9.${NC}  Relational Joins (INNER / LEFT / RIGHT)"
        echo -e "  ${GREEN}10.${NC} Aggregations (COUNT / SUM / AVG / MIN / MAX)"
        echo -e "  ${GREEN}11.${NC} View Schema & Relations Diagram"
        echo -e "  ${BLUE}12.${NC} View Audit Log (WAL)"
        echo -e "  ${YELLOW}13.${NC} SQL Query Mode (Strict ';')"
        echo -e "  ${MAGENTA}14.${NC} Backup & Recovery Center (.tar.gz + SHA-256)"
        echo -e "  ${RED}15.${NC} Disconnect (Back to Main Menu)"
        echo -e "${CYAN}----------------------------------------------------${NC}"
        read -rp "Choose an option [1-15]: " choice

        case "$choice" in
            1)  _guard "CREATE_TABLE" create_table ;;
            2)  list_tables ;;
            3)  _guard "ALTER_TABLE" alter_table ;;
            4)  _guard "DROP_TABLE" drop_table ;;
            5)  _guard "INSERT" insert_into_table ;;
            6)  _guard "SELECT" select_from_table ;;
            7)  _guard "DELETE" delete_from_table ;;
            8)  _guard "UPDATE" update_table ;;
            9)  _guard "SELECT" join_tables ;;
            10) _guard "SELECT" aggregate_table ;;
            11) view_schema_diagram ;;
            12) view_audit_log ;;
            13) _guard "SQL_MODE" sql_query_mode ;;
            14) backup_menu ;;
            15)
                CURRENT_DB=""
                CURRENT_DB_PATH=""
                return
                ;;
            *)
                print_error "Invalid option. Please enter a number from 1 to 15."
                pause_screen
                ;;
        esac
    done
}

main_menu() {
    while true; do
        print_header "Main Menu"
        echo -e "  ${CYAN}1.${NC} Create Database"
        echo -e "  ${CYAN}2.${NC} List Databases"
        echo -e "  ${CYAN}3.${NC} Connect To Database"
        echo -e "  ${CYAN}4.${NC} Drop Database"
        if [[ "$ACTIVE_ROLE" == "ADMIN" ]]; then
            echo -e "  ${MAGENTA}5.${NC} Manage Users & Permissions (Admin RBAC)"
        else
            echo -e "  ${BLUE}5.${NC} View My Permissions"
        fi
        echo -e "  ${YELLOW}6.${NC} Switch User / Lock Session"
        echo -e "  ${RED}7.${NC} Exit"
        echo -e "${CYAN}----------------------------------------------------${NC}"
        read -rp "Choose an option [1-7]: " choice

        case "$choice" in
            1)
                if [[ "$ACTIVE_ROLE" != "ADMIN" ]]; then
                    print_error "Access Denied: Only Administrators can create databases."
                    pause_screen
                else
                    create_database
                fi
                ;;
            2) list_databases ;;
            3) connect_to_database ;;
            4)
                if [[ "$ACTIVE_ROLE" != "ADMIN" ]]; then
                    print_error "Access Denied: Only Administrators can drop databases."
                    pause_screen
                else
                    drop_database
                fi
                ;;
            5)
                if [[ "$ACTIVE_ROLE" == "ADMIN" ]]; then
                    manage_users_menu
                else
                    print_header "My Account Privileges"
                    echo -e "  Username    : ${CYAN}$ACTIVE_USER${NC}"
                    echo -e "  Role        : ${BLUE}$ACTIVE_ROLE${NC}"
                    echo -e "  Permissions : ${GREEN}${ACTIVE_PERMS:-None}${NC}"
                    pause_screen
                fi
                ;;
            6)
                print_info "Session locked."
                sleep 0.5
                authenticate_user
                ;;
            7)
                echo -e "${GREEN}Goodbye!${NC}"
                exit 0
                ;;
            *)
                print_error "Invalid option. Please enter a number from 1 to 7."
                pause_screen
                ;;
        esac
    done
}

authenticate_user
main_menu

