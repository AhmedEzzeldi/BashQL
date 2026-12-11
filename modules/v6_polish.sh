#!/usr/bin/env bash

# ==============================================================================
# 1. ENHANCED SQL WHERE EVALUATOR (LIKE, NOT LIKE, IN, NOT IN, BETWEEN)
# ==============================================================================
_eval_condition() {
    local actual="$1" op="${2^^}" expected="$3" dtype="$4"
    op="$(echo "$op" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"

    case "$op" in
        "LIKE"|"NOT LIKE")
            local pat="$expected"
            pat="$(echo "$pat" | sed -E "s/^['\"]|['\"]$//g")"
            # Convert SQL wildcards (% -> .*, _ -> .) safely
            local regex="^"
            local i ch
            for (( i=0; i<${#pat}; i++ )); do
                ch="${pat:$i:1}"
                case "$ch" in
                    '%') regex+=".*" ;;
                    '_') regex+="." ;;
                    '.'|'^'|'$'|'*'|'+'|'?'|'('|')'|'['|']'|'{'|'}'|'|'|'\\') regex+="\\$ch" ;;
                    *) regex+="$ch" ;;
                esac
            done
            regex+="$"
            local matched=1
            [[ "${actual,,}" =~ ${regex,,} ]] && matched=0
            [[ "$op" == "LIKE" ]] && return $matched
            [[ $matched -ne 0 ]] && return 0 || return 1
            ;;
        "IN"|"NOT IN")
            local list_str="$expected"
            list_str="$(echo "$list_str" | sed -E 's/^\(|\)$//g')"
            IFS=',' read -ra items <<< "$list_str"
            local found=1 it
            for it in "${items[@]}"; do
                it="$(echo "$it" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")"
                if [[ "$actual" == "$it" ]]; then
                    found=0
                    break
                fi
            done
            [[ "$op" == "IN" ]] && return $found
            [[ $found -ne 0 ]] && return 0 || return 1
            ;;
        "BETWEEN")
            if [[ "${expected^^}" =~ ^(.+)[[:space:]]+AND[[:space:]]+(.+)$ ]]; then
                local low high
                low="$(echo "${BASH_REMATCH[1]}" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")"
                high="$(echo "${BASH_REMATCH[2]}" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")"
                if [[ "$dtype" == "int" || "$dtype" == "float" ]]; then
                    awk -v a="$actual" -v l="$low" -v h="$high" 'BEGIN { exit !(a+0 >= l+0 && a+0 <= h+0) }'
                    return $?
                else
                    [[ "$actual" > "$low" || "$actual" == "$low" ]] && [[ "$actual" < "$high" || "$actual" == "$high" ]]
                    return $?
                fi
            fi
            return 1
            ;;
        "="|"==") [[ "$actual" == "$expected" ]] ;;
        "!="|"<>" ) [[ "$actual" != "$expected" ]] ;;
        ">" )
            if [[ "$dtype" == "int" || "$dtype" == "float" ]]; then
                awk -v a="$actual" -v b="$expected" 'BEGIN { exit !(a+0 > b+0) }'
            else
                [[ "$actual" > "$expected" ]]
            fi
            ;;
        "<" )
            if [[ "$dtype" == "int" || "$dtype" == "float" ]]; then
                awk -v a="$actual" -v b="$expected" 'BEGIN { exit !(a+0 < b+0) }'
            else
                [[ "$actual" < "$expected" ]]
            fi
            ;;
        ">=" )
            if [[ "$dtype" == "int" || "$dtype" == "float" ]]; then
                awk -v a="$actual" -v b="$expected" 'BEGIN { exit !(a+0 >= b+0) }'
            else
                [[ "$actual" > "$expected" || "$actual" == "$expected" ]]
            fi
            ;;
        "<=" )
            if [[ "$dtype" == "int" || "$dtype" == "float" ]]; then
                awk -v a="$actual" -v b="$expected" 'BEGIN { exit !(a+0 <= b+0) }'
            else
                [[ "$actual" < "$expected" || "$actual" == "$expected" ]]
            fi
            ;;
        *) return 1 ;;
    esac
}

# Parse WHERE clause into: col | op | val
_parse_where_clause() {
    local w="$1"
    w="$(echo "$w" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
    if [[ "$w" =~ ^([a-zA-Z0-9_]+)[[:space:]]+(NOT[[:space:]]+LIKE|LIKE|NOT[[:space:]]+IN|IN|BETWEEN)[[:space:]]+(.+)$ ]]; then
        local c="${BASH_REMATCH[1]}"
        local o="${BASH_REMATCH[2]^^}"
        local v="${BASH_REMATCH[3]}"
        [[ "$o" == "LIKE" || "$o" == "NOT LIKE" ]] && v="$(echo "$v" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")"
        echo "${c}|${o}|${v}"
        return 0
    elif [[ "$w" =~ ^([a-zA-Z0-9_]+)[[:space:]]*(!=|<>|>=|<=|=|>|<)[[:space:]]*(.+)$ ]]; then
        local c="${BASH_REMATCH[1]}"
        local o="${BASH_REMATCH[2]}"
        local v
        v="$(echo "${BASH_REMATCH[3]}" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")"
        echo "${c}|${o}|${v}"
        return 0
    fi
    return 1
}

# ==============================================================================
# 2. SHA-256 RBAC USER AUTHENTICATION & MANAGEMENT
# ==============================================================================
_USERS_DB_FILE="${SCRIPT_DIR:-.}/.users_auth.db"

_hash_password() {
    local raw="$1"
    printf "DBMS_SALT_2026:%s" "$raw" | sha256sum | awk '{print $1}'
}

_init_auth_db() {
    if [[ ! -f "$_USERS_DB_FILE" ]]; then
        {
            echo "admin|ADMIN|ALL|$(_hash_password "admin123")"
            echo "developer|DEVELOPER|CREATE_DB,USE_DB,CREATE_TABLE,INSERT,SELECT,UPDATE,DELETE,ALTER,INDEX,VIEW|$(_hash_password "dev123")"
            echo "guest|GUEST|USE_DB,SELECT|$(_hash_password "guest123")"
        } > "$_USERS_DB_FILE"
        chmod 600 "$_USERS_DB_FILE" 2>/dev/null || true
    fi
}

_verify_user_password() {
    local uname="$1" pass="$2"
    _init_auth_db
    local line
    line=$(grep "^${uname}|" "$_USERS_DB_FILE" | head -n 1)
    [[ -z "$line" ]] && return 1
    local stored_hash expected_hash
    stored_hash=$(awk -F'|' '{print $4}' <<< "$line")
    expected_hash=$(_hash_password "$pass")
    [[ "$stored_hash" == "$expected_hash" ]]
}

_sql_create_user() {
    local uname="$1" pass="$2" role="${3^^}"
    _init_auth_db
    is_valid_name "$uname" || return 1
    local perms="USE_DB,SELECT"
    case "$role" in
        ADMIN) perms="ALL" ;;
        DEVELOPER) perms="CREATE_DB,USE_DB,CREATE_TABLE,INSERT,SELECT,UPDATE,DELETE,ALTER,INDEX,VIEW" ;;
        GUEST) perms="USE_DB,SELECT" ;;
        *) print_error "Invalid role '$role'. Use ADMIN, DEVELOPER, or GUEST."; return 1 ;;
    esac
    local h
    h=$(_hash_password "$pass")
    grep -v "^${uname}|" "$_USERS_DB_FILE" > "${_USERS_DB_FILE}.tmp" 2>/dev/null || true
    echo "${uname}|${role}|${perms}|${h}" >> "${_USERS_DB_FILE}.tmp"
    mv "${_USERS_DB_FILE}.tmp" "$_USERS_DB_FILE"
    log_wal "SECURITY" "CREATE_USER" "Created user '$uname' with role '$role' (SHA-256)"
    print_success "User '$uname' ($role) created with SHA-256 credentials."
    return 0
}

_sql_show_users() {
    _init_auth_db
    local -a rows=()
    while IFS='|' read -r u r p h; do
        [[ -n "$u" ]] && rows+=("${u}|${r}|${h:0:16}...")
    done < "$_USERS_DB_FILE"
    echo -e "${CYAN}"
    _render_table "Username|Role|SHA256_Hash" "${rows[@]}"
    echo -e "${NC}"
    return 0
}

# ==============================================================================
# 3. INTERACTIVE SQL SHELL WITH READLINE HISTORY (UP/DOWN ARROWS)
# ==============================================================================
_sql_shell_readline() {
    local prompt_str="$1"
    local hist_file="$HOME/.bash_dbms_sql_history"
    touch "$hist_file" 2>/dev/null || true
    if [[ -t 0 ]]; then
        history -r "$hist_file" 2>/dev/null || true
        local input_line=""
        if IFS= read -e -r -p "$prompt_str" input_line; then
            if [[ -n "${input_line// /}" ]]; then
                history -s "$input_line" 2>/dev/null || true
                history -w "$hist_file" 2>/dev/null || true
            fi
            printf "%s" "$input_line"
            return 0
        else
            return 1
        fi
    else
        local input_line=""
        IFS= read -r input_line || return 1
        printf "%s" "$input_line"
        return 0
    fi
}
