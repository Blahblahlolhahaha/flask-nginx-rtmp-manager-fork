#!/bin/bash
# Non-root regression checks; no nettest_root, package installation, or system changes.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
source "$ROOT/setup/installer-runtime.sh"
test_root=$(mktemp -d)
trap 'rm -rf -- "$test_root"' EXIT
export TMPDIR="$test_root"
OSPLOG="$test_root/install.log"
NGINX_BUILD_VERSION=1.22.1
NGINX_RTMP_VERSION=1.2.11
NGINX_ZLIB_VERSION=1.3.1

# Supply valid archives with arbitrary upstream top-level directory names.
download_source() {
  local destination="$2"
  mkdir -p fixture/arbitrary-name
  if [[ "$destination" == nginx.tar.gz ]]; then
    printf '#!/bin/bash\nexit "${CONFIGURE_STATUS:-0}"\n' > fixture/arbitrary-name/configure
    chmod +x fixture/arbitrary-name/configure
  else
    touch fixture/arbitrary-name/config
  fi
  tar -czf "$destination" -C fixture arbitrary-name
  rm -rf fixture
}
make() {
  echo "$*" >> "$test_root/make.log"
  [[ "${MAKE_STATUS:-0}" == 0 ]]
}
build_osp_nginx
[[ $(wc -l < "$test_root/make.log") == 2 ]]
[[ $(find "$test_root" -maxdepth 1 -name 'osp-nginx.*' | wc -l) == 0 ]]

: > "$test_root/make.log"
if (export CONFIGURE_STATUS=1; build_osp_nginx) > "$OSPLOG" 2>&1; then
  echo 'FAIL: configure failure was ignored'; exit 1
fi
[[ ! -s "$test_root/make.log" ]]
if (MAKE_STATUS=1; build_osp_nginx) > "$OSPLOG" 2>&1; then
  echo 'FAIL: compilation failure was ignored'; exit 1
fi
[[ $(wc -l < "$test_root/make.log") == 1 ]]
[[ $(find "$test_root" -maxdepth 1 -name 'osp-nginx.*' | wc -l) == 0 ]]

# Restore the real download helper and simulate HTTP errors / invalid payloads.
source "$ROOT/setup/installer-runtime.sh"
curl() { return 22; }
if (download_source https://invalid.example/source.tar.gz "$test_root/source.tar.gz") > "$OSPLOG" 2>&1; then
  echo 'FAIL: HTTP error was ignored'; exit 1
fi
curl() { printf 'not an archive' > "$test_root/source.tar.gz"; }
if (download_source https://invalid.example/source.tar.gz "$test_root/source.tar.gz") > "$OSPLOG" 2>&1; then
  echo 'FAIL: invalid archive was accepted'; exit 1
fi

# Exercise venv migration with an inert fake interpreter.
OSP_PYENV_ROOT="$test_root/pyenv"
python="$OSP_PYENV_ROOT/versions/$OSP_PYTHON_VERSION/bin/python"
mkdir -p "$(dirname "$python")"
printf '#!/bin/bash\nif [[ "$*" == *"-m venv"* ]]; then mkdir -p "$3/bin"; cp "$0" "$3/bin/python"; fi\n' > "$python"
chmod +x "$python"
install_osp_python() { :; }
mkdir -p "$test_root/venv/bin"
printf '#!/bin/bash\necho /usr/bin/python3.12\n' > "$test_root/venv/bin/python"
chmod +x "$test_root/venv/bin/python"
touch "$test_root/venv/old-marker"
prepare_osp_venv "$test_root/venv"
[[ ! -f "$test_root/venv/old-marker" ]]
backups=("$test_root"/venv.backup.*)
[[ ${#backups[@]} == 1 && -f "${backups[0]}/old-marker" ]]
# Matching interpreter should retain the current venv, not back it up again.
printf '#!/bin/bash\nif [[ "$1" == -c ]]; then echo "%s"; fi\n' "$python" > "$test_root/venv/bin/python"
touch "$test_root/venv/current-marker"
prepare_osp_venv "$test_root/venv"
[[ -f "$test_root/venv/current-marker" ]]
echo 'PASS: Nginx extraction, failure handling, cleanup, and venv migration'
