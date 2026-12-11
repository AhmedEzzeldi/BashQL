#!/usr/bin/env bash

# Validate Database, Table, or Column Name
# Rules: Non-empty, starts with letter or underscore, alphanumeric + underscore only, not a SQL keyword
is_valid_name() {
    local name="$1"

    if [[ -z "$name" ]]; then
        print_error "Name cannot be empty."
        return 1
    fi

    if [[ ! "$name" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
        print_error "Invalid name '$name'. Use only letters, numbers, and underscores (must start with a letter or _)."
        return 1
    fi

    # Prevent reserved keywords (case-insensitive)
    local upper_name="${name^^}"
    case "$upper_name" in
        SELECT|FROM|WHERE|INSERT|INTO|VALUES|UPDATE|SET|DELETE|CREATE|DROP|TABLE|DATABASE|INT|STR)
            print_error "'$name' is a reserved keyword."
            return 1
            ;;
    esac

    return 0
}
# Validate Data Type Value (int, str, float, bool, date, email)
validate_value_by_type() {
    local value="$1"
    local dtype="$2"

    # Disallow field delimiter '|' in any value
    if [[ "$value" == *"|"* ]]; then
        print_error "Value cannot contain the '|' character."
        return 1
    fi

    case "$dtype" in
        int)
            if [[ ! "$value" =~ ^-?[0-9]+$ ]]; then
                print_error "Invalid integer '$value'. Expected a whole number (e.g. 42)."
                return 1
            fi
            ;;
        float)
            if [[ ! "$value" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then
                print_error "Invalid float '$value'. Expected a decimal number (e.g. 3.75)."
                return 1
            fi
            ;;
        bool)
            if [[ ! "${value,,}" =~ ^(true|false)$ ]]; then
                print_error "Invalid boolean '$value'. Expected 'true' or 'false'."
                return 1
            fi
            ;;
        date)
            if [[ ! "$value" =~ ^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$ ]]; then
                print_error "Invalid date '$value'. Expected format YYYY-MM-DD (e.g. 2026-12-07)."
                return 1
            fi
            ;;
        email)
            if [[ ! "$value" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; then
                print_error "Invalid email '$value'. Expected format user@domain.com."
                return 1
            fi
            ;;
        str)
            if [[ -z "$value" ]]; then
                print_error "String value cannot be empty."
                return 1
            fi
            ;;
        *)
            print_error "Unsupported data type '$dtype'."
            return 1
            ;;
    esac

    return 0
}