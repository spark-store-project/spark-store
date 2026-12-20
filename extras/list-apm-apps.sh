#!/usr/bin/env bash

_spark_apm_compat_load() {
    local lib="${SPARK_APM_COMPAT_LIB:-}" dir
    [ -n "$lib" ] && [ -r "$lib" ] && { . "$lib"; return 0; }
    dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
    for lib in \
        "/opt/durapps/spark-store/bin/bashimport/spark-apm-compat.sh" \
        "$dir/../bashimport/spark-apm-compat.sh" \
        "$dir/../../durapps/spark-store/bin/bashimport/spark-apm-compat.sh" \
        "$dir/../tool/bashimport/spark-apm-compat.sh"; do
        [ -r "$lib" ] && { . "$lib"; return 0; }
    done
    return 1
}
_spark_apm_compat_load || true

SHOW_DESKTOP=false

function show_help() {
    echo "Usage: $(basename "$0") [OPTIONS] [KEYWORD]"
    echo ""
    echo "List installed APM packages or desktop applications."
    echo ""
    echo "Options:"
    echo "  -d, --desktop       List only desktop applications (with .desktop files)"
    echo "  -h, --help          Show this help message"
    echo ""
    echo "Arguments:"
    echo "  KEYWORD             Filter results by keyword (optional)"
    echo ""
    echo "Examples:"
    echo "  $(basename "$0")                    # List all installed packages"
    echo "  $(basename "$0") firefox            # Search for firefox in packages"
    echo "  $(basename "$0") -d                 # List all desktop applications"
    echo "  $(basename "$0") --desktop firefox  # Search for desktop apps named firefox"
}

if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    show_help
    exit 0
fi

if [[ "$1" == "-d" || "$1" == "--desktop" ]]; then
    SHOW_DESKTOP=true
    SEARCH_KEYWORD="${2:-}"
else
    SEARCH_KEYWORD="${1:-}"
fi

function get_desktop_name() {
    local desktop_file="$1"
    local name=""
    
    if [[ -f "$desktop_file" ]]; then
        name=$(grep -m1 '^Name=' "$desktop_file" | cut -d= -f2-)
    fi
    
    echo "$name"
}

if [[ "$SHOW_DESKTOP" == "true" ]]; then
    echo "正在扫描已安装包中的桌面应用..."
    echo ""
    
    installed_pkgs=$(spark_apm_installed_names | sort)
    
    if [[ -z "$installed_pkgs" ]]; then
        echo "未找到匹配的已安装包"
        exit 0
    fi
    
    printf "%-35s %-20s %-10s | %s\n" "PKGNAME" "VERSION" "ARCH" "DESCRIPTION"
    printf "%-35s-%-20s-%-10s-+-%s\n" "-----------------------------------" "--------------------" "----------" "---------"
    
    while IFS= read -r pkgname; do
        [[ -z "$pkgname" ]] && continue
        
        IFS=$'\t' read -r version arch description < <(spark_apm_show_summary "$pkgname")
        [[ -z "$arch" ]] && arch="amd64"

        while IFS=$'\t' read -r df app_name _icon; do
            [[ -n "$df" && -n "$app_name" ]] || continue
            if [[ -n "$SEARCH_KEYWORD" ]]; then
                if [[ "$app_name" =~ $SEARCH_KEYWORD ]] || [[ "$pkgname" =~ $SEARCH_KEYWORD ]]; then
                    printf "%-35s %-20s %-10s | %s\n" "$pkgname" "$version" "$arch" "$app_name"
                fi
            else
                printf "%-35s %-20s %-10s | %s\n" "$pkgname" "$version" "$arch" "$app_name"
            fi
        done < <(spark_apm_desktop_entries "$pkgname")
    done <<< "$installed_pkgs"
    
    exit 0
fi

if [[ -n "$SEARCH_KEYWORD" ]]; then
    installed_pkgs=$(spark_apm_installed_names | grep -i "${SEARCH_KEYWORD}" | sort)
    
    if [[ -z "$installed_pkgs" ]]; then
        echo "未找到匹配的已安装包"
        exit 0
    fi
    
    printf "%-35s %-20s %-10s | %s\n" "PKGNAME" "VERSION" "ARCH" "DESCRIPTION"
    printf "%-35s-%-20s-%-10s-+-%s\n" "-----------------------------------" "--------------------" "----------" "---------"
    
    while IFS= read -r pkgname; do
        [[ -z "$pkgname" ]] && continue
        
        IFS=$'\t' read -r version arch description < <(spark_apm_show_summary "$pkgname")
        
        [[ -z "$arch" ]] && arch="amd64"
        
        printf "%-35s %-20s %-10s | %s\n" "$pkgname" "$version" "$arch" "${description:0:50}"
    done <<< "$installed_pkgs"
    
    exit 0
fi

if [[ "$SHOW_DESKTOP" == "false" && -z "$SEARCH_KEYWORD" ]]; then
    spark_apm_installed_records | \
        while IFS=$'\t' read -r pkgname version arch flags; do
            [[ -n "$pkgname" ]] || continue
            printf "%-35s %-20s %-8s [%s]\n" "$pkgname" "$version" "$arch" "$flags"
        done | sort
    
    exit 0
fi
