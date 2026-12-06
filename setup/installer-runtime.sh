#!/bin/bash
# Shared helpers for osp-config.sh. Sourcing this file has no system side effects.
OSP_PYTHON_VERSION="${OSP_PYTHON_VERSION:-3.10.19}"
OSP_PYENV_ROOT="${OSP_PYENV_ROOT:-/opt/osp-pyenv}"
OSP_PYENV_VERSION="v2.6.13"
NGINX_STICKY_REVISION="6fe17af5a07aa6782d0080d4255b0f4a9de18125"

osp_die() {
  echo "ERROR: $* See ${OSPLOG:-installer.log}." >&2
  exit 1
}

install_osp_python() {
  # Keep Python out of /root so systemd's www-data user can execute it.
  if [[ ! -x "$OSP_PYENV_ROOT/bin/pyenv" ]]; then
    git clone --depth 1 --branch "$OSP_PYENV_VERSION" https://github.com/pyenv/pyenv.git "$OSP_PYENV_ROOT" || osp_die "Could not install pyenv"
  fi
  PYENV_ROOT="$OSP_PYENV_ROOT" "$OSP_PYENV_ROOT/bin/pyenv" install -s "$OSP_PYTHON_VERSION" || osp_die "Could not build Python $OSP_PYTHON_VERSION"
}

prepare_osp_venv() {
  local venv="$1" python="$OSP_PYENV_ROOT/versions/$OSP_PYTHON_VERSION/bin/python"
  local existing_python backup
  install_osp_python
  # A venv cannot safely be upgraded across Python versions in place.
  if [[ -e "$venv" || -L "$venv" ]]; then
    existing_python=$("$venv/bin/python" -c 'import sys; print(sys._base_executable)' 2>/dev/null) || existing_python=""
    if [[ "$existing_python" != "$python" ]]; then
      backup="${venv}.backup.$(date +%Y%m%d%H%M%S).$$"
      mv -- "$venv" "$backup" || osp_die "Could not back up $venv"
      echo "Preserved previous virtual environment at $backup"
    fi
  fi
  "$python" -m venv "$venv" || osp_die "Could not create $venv"
  # New pip rejects metadata in some of OSP's legacy dependencies.
  "$venv/bin/python" -m pip install 'pip==24.0' 'setuptools==69.5.1' 'wheel==0.41.1' || osp_die "Could not prepare pip in $venv"
}

install_osp_requirements() {
  local venv="$1" requirements="$2" removals="${3:-}"
  prepare_osp_venv "$venv"
  if [[ -n "$removals" ]]; then
    "$venv/bin/python" -m pip uninstall -r "$removals" -y || osp_die "Could not remove obsolete dependencies"
  fi
  local constraints
  constraints="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/runtime-constraints.txt"
  "$venv/bin/python" -m pip install -c "$constraints" -r "$requirements" || osp_die "Could not install $requirements"
}

download_source() {
  local url="$1" destination="$2"
  curl --fail --location --show-error --retry 3 --connect-timeout 30 \
    --output "$destination" "$url" || osp_die "Download failed: $url"
  tar -tzf "$destination" >/dev/null || osp_die "Invalid source archive: $url"
}

patch_osp_sticky_module() {
  local source="$1/ngx_http_sticky_misc.c"
  # This pinned fork defines OpenSSL constants unconditionally. Preserve the
  # platform's definitions and provide fallbacks only when they are absent.
  grep -Eq '^#define SHA_CBLOCK[[:space:]]+64$' "$source" || osp_die "Unexpected sticky-module source; cannot apply OpenSSL compatibility fix"
  sed -i -E '/^#define (MD5_CBLOCK|MD5_LBLOCK|MD5_DIGEST_LENGTH|SHA_CBLOCK|SHA_DIGEST_LENGTH)[[:space:]]/s/^#define ([A-Z0-9_]+)(.*)$/#ifndef \1\n#define \1\2\n#endif/' "$source" || osp_die "Could not patch sticky-module OpenSSL constants"
}

build_osp_nginx() (
  # Private workspace prevents stale archives and wget's .1 suffixes on retries.
  local work
  work=$(mktemp -d "${TMPDIR:-/tmp}/osp-nginx.XXXXXXXX") || osp_die "Could not create Nginx build directory"
  trap 'rm -rf -- "$work"' EXIT
  cd "$work" || osp_die "Could not enter Nginx build directory"
  download_source "https://nginx.org/download/nginx-$NGINX_BUILD_VERSION.tar.gz" nginx.tar.gz
  download_source "https://codeload.github.com/winshining/nginx-http-flv-module/tar.gz/refs/tags/v$NGINX_RTMP_VERSION" flv.tar.gz
  download_source "https://zlib.net/fossils/zlib-$NGINX_ZLIB_VERSION.tar.gz" zlib.tar.gz
  download_source "https://codeload.github.com/Refinitiv/nginx-sticky-module-ng/tar.gz/$NGINX_STICKY_REVISION" sticky.tar.gz
  local component
  for component in nginx flv zlib sticky; do
    mkdir "$component" || osp_die "Could not create source directory"
    tar -xzf "$component.tar.gz" -C "$component" --strip-components=1 || osp_die "Could not extract $component"
  done
  [[ -f flv/config && -f sticky/config ]] || osp_die "Nginx module config is missing"
  patch_osp_sticky_module "$work/sticky"
  cd nginx || osp_die "Nginx source is missing"
  ./configure --with-http_ssl_module --with-http_v2_module \
    --with-http_auth_request_module --with-http_stub_status_module \
    --add-module=../flv --add-module=../sticky --with-zlib=../zlib \
    --with-cc-opt="-Wimplicit-fallthrough=0" || osp_die "Nginx configure failed"
  make -j"${OSP_BUILD_JOBS:-2}" || osp_die "Nginx compilation failed"
  make install || osp_die "Nginx installation failed"
)
