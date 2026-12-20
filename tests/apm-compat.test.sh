#!/bin/bash
# =============================================================================
# apm-compat.test.sh —— apm cli 兼容层（优先 JSON，旧 APM 降级）测试
# =============================================================================
set -u

REPO_ROOT="$(cd -- "$(dirname -- "$(readlink -f -- "$0")")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/spark-apm-compat-test.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

PASSED=0
FAILED=0
pass() { PASSED=$((PASSED + 1)); }
fail() {
    FAILED=$((FAILED + 1))
    printf 'FAIL: %s\n' "$*" >&2
}
assert_eq() {
    if [ "$2" = "$3" ]; then pass; else
        fail "$1"
        printf '  expected: %q\n  actual:   %q\n' "$2" "$3" >&2
    fi
}

mkdir -p "$WORK/bin"
cat > "$WORK/bin/apm" <<'EOF'
#!/bin/bash
if [ "$1" = "cli" ]; then
  [ "${APM_FAKE_CLI:-1}" = "1" ] || exit 1
  case "$2" in
    capabilities) echo '{"schema":1,"command":"capabilities"}' ;;
    list)
      case "$3" in
        --installed) echo '{"schema":1,"packages":[{"name":"fake-app","installed":true,"installed_version":"1.0","candidate_version":"1.0","architecture":"all","automatic":false,"local":false,"upgradable":false}]}' ;;
        --upgradable) echo '{"schema":1,"packages":[{"name":"fake-app","installed":true,"installed_version":"1.0","candidate_version":"2.0","architecture":"all","upgradable":true}]}' ;;
      esac ;;
    show) echo '{"schema":1,"packages":[{"name":"fake-app","installed":true,"installed_version":"1.0","version":"1.0","architecture":"all","description":"Fake desc","fields":{}}]}' ;;
    entries) echo '{"schema":1,"packages":[{"package":"fake-app","applications_dir":true,"applications":[{"file":"/fake/fake-app.desktop","name":"Fake App","icon":"fake-icon","no_display":false,"hidden":false}],"icons":[],"bins":[]}]}' ;;
    *) exit 1 ;;
  esac
  exit 0
fi
case "$1" in
  list)
    if [ "$2" = "--installed" ]; then
      printf 'Listing...\nfake-app/main,now 1.0 all [installed]\n'
    else
      printf 'Listing...\nfake-app/main 2.0 all [upgradable from: 1.0]\n'
    fi ;;
  show) printf 'Package: fake-app\nVersion: 1.0\nArchitecture: all\nDescription: Fake desc\n' ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$WORK/bin/apm"

run_case() {
    local mode="$1"
    local output
    output="$(
        PATH="$WORK/bin:$PATH" \
        SPARK_APM_DISABLE_CLI="$([ "$mode" = legacy ] && echo 1 || echo 0)" \
        bash -c '
            . "$1/tool/bashimport/spark-apm-compat.sh"
            printf "names=%s\n" "$(spark_apm_installed_names | paste -sd, -)"
            spark_apm_is_installed fake-app && echo installed=yes
            printf "upgradable=%s\n" "$(spark_apm_upgradable_tsv)"
            printf "show=%s\n" "$(spark_apm_show_summary fake-app | tr "\t" "|")"
        ' _ "$REPO_ROOT"
    )"
    assert_eq "$mode names" "names=fake-app" "$(printf '%s\n' "$output" | sed -n 1p)"
    assert_eq "$mode installed" "installed=yes" "$(printf '%s\n' "$output" | sed -n 2p)"
    assert_eq "$mode upgradable" "upgradable=fake-app 2.0 1.0" "$(printf '%s\n' "$output" | sed -n 3p)"
    assert_eq "$mode show" "show=1.0|all|Fake desc" "$(printf '%s\n' "$output" | sed -n 4p)"
}

run_case cli
run_case legacy

out="$(
    PATH="$WORK/bin:$PATH" bash -c '
        . "$1/tool/bashimport/spark-apm-compat.sh"
        spark_apm_desktop_entries fake-app
    ' _ "$REPO_ROOT"
)"
assert_eq "desktop entries 使用 CLI" "/fake/fake-app.desktop	Fake App	fake-icon" "$out"

printf '\n通过 %d 项，失败 %d 项\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
