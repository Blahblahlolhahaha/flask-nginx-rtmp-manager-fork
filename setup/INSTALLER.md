# Installer runtime and source downloads

`osp-config.sh` uses `setup/installer-runtime.sh` for Python environments and
Nginx compilation. Run the installer from the repository as usual:

```sh
sudo bash ./osp-config.sh
```

## Python

OSP's legacy requirements are not compatible with the system Python 3.12 on
Ubuntu 24.04. The installer builds Python **3.10.19** using pyenv **v2.6.13** in
`/opt/osp-pyenv`. It does not replace `/usr/bin/python3`, change shell startup
files, or require pyenv shims in systemd. Existing service executable paths
(`/opt/osp/venv/bin/...`, etc.) remain unchanged. Keep `/opt/osp-pyenv` installed:
the virtual environments depend on its interpreter.

The installer installs Python build dependencies through apt. Building Python
requires additional time, disk space, and access to GitHub and python.org.
`OSP_PYTHON_VERSION` and `OSP_PYENV_ROOT` may be overridden in the installer
environment, but the default Python version is the one tested against the core
requirements. The pyenv directory and its parents must be executable/readable
by service users; do not put it under `/root`.

When an existing venv uses a different base interpreter (including the failed
Python 3.12 installation), it is renamed to `venv.backup.<timestamp>.<pid>`
before a new one is created. Application files and databases are not touched by
this helper. Stop the relevant services and back up application configuration
and databases before repairing an existing installation. Backups are retained
for manual recovery, not automatically restored after a failed dependency install.

pip 24.0, setuptools 69.5.1, and wheel 0.41.1 are used for the legacy requirements.
`setup/runtime-constraints.txt` also pins zope.event 4.6 and zope.interface 5.5.2
for core/RTMP/proxy dependency installs. Newer Zope distribution metadata caused
gevent's legacy pkg_resources plugin loader to fail during RTMP startup, despite
`pip check` passing. This is a compatibility repair, not a modernization or
security audit of OSP's old dependency pins.

## Nginx

- Downloads use HTTPS, HTTP error checking, retries, and archive validation.
- zlib uses its versioned `fossils` URL instead of the moving release directory.
- The unavailable Bitbucket sticky-module archive is replaced by the Refinitiv
  GitHub fork, pinned to commit `6fe17af5a07aa6782d0080d4255b0f4a9de18125`.
- Before configuring Nginx, the installer guards the sticky fork's MD5/SHA
  fallback constants with `#ifndef`. This fixes the `SHA_CBLOCK` redefinition
  seen with Ubuntu's OpenSSL headers without disabling `-Werror`. A missing or
  unexpected source file stops the build rather than silently skipping the fix.
- Each build uses a private temporary directory and extracts archives into
  predictable names, independent of upstream directory names.
- Download, extraction, configuration, and compilation failures stop the install
  before configuration copying or service startup. Temporary sources are cleaned
  up on exit. Output is retained in `/var/log/osp/installer.log`.
- Nginx/FLV/zlib versions are otherwise unchanged. A separate security upgrade
  should be evaluated before production exposure.

## Validation

Non-root regression tests (no network or system changes):

```sh
bash -n osp-config.sh setup/installer-runtime.sh tests/installer-runtime.sh
bash tests/installer-runtime.sh
```

Tests compile the guarded digest constants with `-Werror`, both with existing
header-style definitions and without them. They also cover archive layout
independence, configure/compile/download failures,
workspace cleanup, and venv migration/reuse. The core requirements were also
installed in a disposable Python 3.10.19 environment, `pip check` passed, and
`flask_limiter`, `psycopg2`, `gevent`, and `aiohttp` imported successfully.

The real Nginx sources compiled together locally with `make install` intercepted
(no system installation). The test host uses GCC 16; its new warnings needed a
local compiler wrapper with `-Wno-error`. That wrapper is not part of the
installer. A complete Ubuntu 24.04 installation, actual pyenv Python compilation,
and systemd/application startup still require testing on a disposable target VM.

### RTMP smoke tests

Run using a Python 3.10.19 venv with the RTMP requirements and shared constraints:

```sh
/path/to/venv/bin/python -m pip install -c setup/runtime-constraints.txt -r installs/osp-rtmp/setup/requirements.txt
/path/to/venv/bin/python tests/rtmp-smoke.py
# Optional real loopback media test (requires ffmpeg/ffprobe and built Nginx):
NGINX_TEST_BINARY=/absolute/path/to/nginx /path/to/venv/bin/python tests/rtmp-smoke.py
```

Validated: dependency installation and `pip check`; RTMP app startup; normal and
adaptive publish redirects and rejected keys with mocked Core responses; real
Gunicorn gevent-websocket worker startup; repository RTMP configuration parsing
with temporary filesystem paths; and H.264 publish/receive between two FFmpeg
clients through Nginx on loopback. The media test uses a minimal configuration,
not the full authenticated OSP pipeline. Real Core/database authentication,
adaptive transcoding, HLS playback, recordings, and remote OBS publishing remain
untested. Tests use disposable directories, loopback ports, and no root access.

The standalone legacy edge installer and Docker build scripts are not changed;
those entry points do not automatically apply the new runtime constraints.
