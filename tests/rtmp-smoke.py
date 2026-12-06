"""Run with the RTMP venv's Python; no root or real OSP Core required.

Optional: NGINX_TEST_BINARY=/path/to/nginx enables a loopback RTMP transport test.
"""
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "installs/osp-rtmp"))
os.environ.update(
    OSP_API_HOST="http://127.0.0.1:5010",
    OSP_RTMP_SECRETKEY="local-smoke-test-only",
    OSP_RTMP_DEBUG="false",
)
from app import app  # Apply gevent monkey patches before other test imports.

import json
import socket
import subprocess
import tempfile
import time
import urllib.request
from unittest.mock import Mock, patch


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def stop(process):
    if process is not None and process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


client = app.test_client()
assert client.get("/api/server/ping").json == {"results": {"message": "pong"}}
for stream_type, destination in [("normal", "stream-data"), ("adaptive", "stream-data-adapt")]:
    response = Mock(status_code=200)
    response.json.return_value = {"results": {
        "success": True, "channelLoc": "test-channel", "type": stream_type,
    }}
    with patch("blueprints.rtmp.requests.post", return_value=response):
        result = client.post("/auth-key", data={"name": "test-key", "addr": "127.0.0.1"})
    assert result.status_code == 302
    assert result.location == f"rtmp://127.0.0.1/{destination}/test-channel"
with patch("blueprints.rtmp.requests.post", return_value=Mock(status_code=403)):
    assert client.post("/auth-key", data={"name": "invalid", "addr": "127.0.0.1"}).status_code == 400
print("PASS: app startup, health endpoint, publish redirects, rejected key (mocked Core)")

port = free_port()
with tempfile.TemporaryFile(mode="w+") as log:
    worker = subprocess.Popen([
        str(Path(sys.executable).parent / "gunicorn"), "app:app",
        "-k", "geventwebsocket.gunicorn.workers.GeventWebSocketWorker",
        "-w", "1", "--bind", f"127.0.0.1:{port}",
    ], cwd=ROOT / "installs/osp-rtmp", stdout=log, stderr=log)
    try:
        for _ in range(50):
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/server/ping", timeout=1) as response:
                    assert json.load(response)["results"]["message"] == "pong"
                break
            except OSError:
                if worker.poll() is not None:
                    log.seek(0)
                    raise AssertionError(log.read())
                time.sleep(0.1)
        else:
            raise AssertionError("Gunicorn did not become ready")
        print("PASS: real Gunicorn gevent-websocket worker serves HTTP")
    finally:
        stop(worker)

binary = os.environ.get("NGINX_TEST_BINARY")
if not binary:
    print("SKIP: RTMP media transport (set NGINX_TEST_BINARY to enable)")
    sys.exit(0)

with tempfile.TemporaryDirectory(prefix="osp-rtmp-smoke-") as folder:
    prefix = Path(folder)
    (prefix / "logs").mkdir()
    port = free_port()
    # Validate the repository's RTMP directives, redirecting filesystem paths
    # into the temporary workspace. Do not start this production configuration.
    production = (ROOT / "installs/osp-rtmp/setup/nginx/services/osp-rtmp.conf").read_text()
    production = production.replace("/opt/osp-rtmp/rtmpsocket", str(prefix / "sockets"))
    production = production.replace("/var/www", str(prefix / "www"))
    production = production.replace("/usr/local/nginx/conf/custom", str(prefix / "custom"))
    (prefix / "custom").mkdir()
    (prefix / "www").mkdir()
    (prefix / "sockets").mkdir()
    for source in (ROOT / "installs/osp-rtmp/setup/nginx/custom").glob("osp-rtmp-custom-ome.*"):
        (prefix / "custom" / source.name).write_text(source.read_text())
    production_config = prefix / "production.conf"
    production_config.write_text(f"error_log {prefix}/error.log;\npid {prefix}/nginx.pid;\nevents {{}}\n" + production)
    subprocess.run([binary, "-p", folder + "/", "-c", str(production_config), "-t"], check=True)
    print("PASS: repository RTMP service configuration parses")
    config = prefix / "nginx.conf"
    config.write_text(f"""daemon off;
master_process off;
pid {prefix}/nginx.pid;
error_log {prefix}/error.log info;
events {{ worker_connections 64; }}
rtmp {{ server {{ listen 127.0.0.1:{port};
    application smoke {{ live on; record off; }}
}} }}
""")
    subprocess.run([binary, "-p", folder + "/", "-c", str(config), "-t"], check=True)
    nginx = subprocess.Popen([binary, "-p", folder + "/", "-c", str(config)])
    publisher = None
    try:
        time.sleep(0.5)
        assert nginx.poll() is None, "Nginx did not start"
        url = f"rtmp://127.0.0.1:{port}/smoke/test"
        with (prefix / "publisher.log").open("w") as log:
            publisher = subprocess.Popen([
                "ffmpeg", "-hide_banner", "-loglevel", "error", "-re",
                "-f", "lavfi", "-i", "testsrc2=size=160x120:rate=10",
                "-t", "15", "-c:v", "libx264", "-preset", "ultrafast",
                "-tune", "zerolatency", "-g", "10", "-f", "flv", url,
            ], stdout=log, stderr=log)
            time.sleep(2)
            assert publisher.poll() is None, "FFmpeg publisher failed"
            output = prefix / "received.flv"
            subprocess.run([
                "ffmpeg", "-hide_banner", "-loglevel", "error", "-i", url,
                "-t", "2", "-c", "copy", "-y", str(output),
            ], check=True, timeout=20)
            probe = subprocess.run([
                "ffprobe", "-v", "error", "-select_streams", "v:0",
                "-count_packets", "-show_entries", "stream=codec_name,nb_read_packets",
                "-of", "json", str(output),
            ], check=True, capture_output=True, text=True)
            stream = json.loads(probe.stdout)["streams"][0]
            assert stream["codec_name"] == "h264"
            assert int(stream["nb_read_packets"]) > 0
            print("PASS: FFmpeg publishes H.264 over RTMP; a second client receives video")
    finally:
        stop(publisher)
        stop(nginx)
