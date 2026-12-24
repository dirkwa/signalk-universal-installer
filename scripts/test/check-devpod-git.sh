#!/usr/bin/env bash
# Verifies devpod_ensure_git in installer/linux/signalk.tmpl, which
# `signalk devpod up` runs before devpod clones the workspace, on a hermetic
# PATH with id, sudo, apt-get and dnf stubbed:
#   1. git present: nothing is installed.
#   2. No git, apt: `apt-get update` then
#      `apt-get install -y --no-install-recommends git`, through sudo.
#   3. No git, dnf: `dnf install -y git`, through sudo.
#   4. Running as root: no sudo.
#   5. The install fails, or there is no package manager: exit 1 with the
#      manual command.
#   6. No git and no sudo as a user: exit 1, nothing installed.
# Run from the repo root.

set -euo pipefail

TMPL="${TMPL:-installer/linux/signalk.tmpl}"
if [[ ! -f "$TMPL" ]]; then
    echo "[ERR] $TMPL not found (run from repo root)" >&2
    exit 2
fi

FN=$(awk '/^devpod_ensure_git\(\) \{/{p=1} p{print} p && /^\}/{exit}' "$TMPL")
if [[ "$FN" != *'devpod_ensure_git() {'* ]]; then
    echo "[ERR] could not extract devpod_ensure_git from $TMPL" >&2
    exit 2
fi
UP_FIRST=$(awk '/^cmd_devpod\(\) \{/{p=1} p && /^        up\)/{getline; print; exit}' "$TMPL")
if [[ ! "$UP_FIRST" =~ ^\ *devpod_ensure_git$ ]]; then
    echo "[ERR] cmd_devpod's up branch does not start with devpod_ensure_git" >&2
    exit 2
fi

fail=0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

ok()   { echo "  [OK]   $1"; }
miss() { echo "  [MISS] $1"; fail=1; }

# Each case gets a fresh bin dir; $LOG records every stubbed call.
# STUB_UID sets what `id -u` answers; INSTALL_OK=0 makes the package
# manager fail without providing git.
setup() {
    bin="$tmp/$1"
    mkdir -p "$bin"
    : > "$tmp/$1.log"
    for t in bash cat chmod; do
        ln -s "$(command -v "$t")" "$bin/$t"
    done
    cat > "$bin/id" <<'STUB'
#!/bin/bash
[[ "$1" == "-u" ]] && echo "${STUB_UID:-1000}"
STUB
    chmod +x "$bin/id"
}

stub_sudo() {
    cat > "$bin/sudo" <<'STUB'
#!/bin/bash
echo "sudo $*" >> "$LOG"
exec "$@"
STUB
    chmod +x "$bin/sudo"
}

# $1 = apt-get or dnf
stub_pm() {
    cat > "$bin/$1" <<STUB
#!/bin/bash
echo "$1 \$*" >> "\$LOG"
[[ "\${INSTALL_OK:-1}" == 1 ]] || exit 100
if [[ "\$1" == "install" ]]; then
    printf '#!/bin/bash\n' > "$bin/git"
    chmod +x "$bin/git"
fi
STUB
    chmod +x "$bin/$1"
}

# run CASE [VAR=value ...]
run() {
    local case="$1"
    shift
    (
        # shellcheck disable=SC2163  # the arguments are VAR=value assignments
        if [[ $# -gt 0 ]]; then export "$@"; fi
        LOG="$tmp/$case.log" PATH="$bin" \
            bash -c "set -euo pipefail; $FN
devpod_ensure_git" > "$tmp/$case.out" 2>&1
    )
}

echo "1. git present"
setup present
stub_sudo
stub_pm apt-get
printf '#!/bin/bash\n' > "$bin/git"
chmod +x "$bin/git"
if run present && [[ ! -s "$tmp/present.log" ]]; then
    ok "returns without installing"
else
    miss "installed or failed with git present: $(cat "$tmp/present.log" "$tmp/present.out")"
fi

echo "2. No git, apt"
setup apt
stub_sudo
stub_pm apt-get
if run apt && [[ -x "$bin/git" ]]; then
    ok "git installed"
else
    miss "git not installed: $(cat "$tmp/apt.out")"
fi
if [[ "$(cat "$tmp/apt.log")" == "sudo apt-get update
apt-get update
sudo apt-get install -y --no-install-recommends git
apt-get install -y --no-install-recommends git" ]]; then
    ok "apt-get update, then install without recommends, through sudo"
else
    miss "unexpected calls: $(cat "$tmp/apt.log")"
fi

echo "3. No git, dnf"
setup dnf
stub_sudo
stub_pm dnf
if run dnf && [[ "$(cat "$tmp/dnf.log")" == "sudo dnf install -y git
dnf install -y git" ]]; then
    ok "dnf install -y git through sudo"
else
    miss "unexpected: $(cat "$tmp/dnf.log" "$tmp/dnf.out")"
fi

echo "4. Root"
setup root
stub_pm apt-get
if run root STUB_UID=0 && [[ -x "$bin/git" ]] \
    && ! grep -q '^sudo' "$tmp/root.log"; then
    ok "installs without sudo"
else
    miss "unexpected: $(cat "$tmp/root.log" "$tmp/root.out")"
fi

echo "5. Install fails"
setup fails
stub_sudo
stub_pm apt-get
if ! run fails INSTALL_OK=0 \
    && grep -q 'sudo apt-get install git' "$tmp/fails.out" \
    && ! grep -q 'apt-get install' "$tmp/fails.log"; then
    ok "failed update: exit 1 with the manual command, no install attempted"
else
    miss "unexpected: $(cat "$tmp/fails.log" "$tmp/fails.out")"
fi
setup nopm
stub_sudo
if ! run nopm && grep -q 'sudo apt-get install git' "$tmp/nopm.out"; then
    ok "no package manager: exit 1 with the manual command"
else
    miss "unexpected: $(cat "$tmp/nopm.out")"
fi

echo "6. No sudo"
setup nosudo
stub_pm apt-get
if ! run nosudo && [[ ! -s "$tmp/nosudo.log" ]] \
    && grep -q 'sudo is missing' "$tmp/nosudo.out"; then
    ok "exit 1, nothing installed"
else
    miss "unexpected: $(cat "$tmp/nosudo.log" "$tmp/nosudo.out")"
fi

if [[ "$fail" -ne 0 ]]; then
    echo "[FAIL] devpod git check" >&2
    exit 1
fi
echo "[PASS] devpod git check"
