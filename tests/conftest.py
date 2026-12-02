"""A moto S3 server for the tests, reached over HTTP as an S3-compatible endpoint, which
records the GET requests for objects it answers and the bytes it sends back."""

import importlib.util
import os
import sys
import threading
import urllib.parse
import urllib.request
from importlib.machinery import SourceFileLoader
from pathlib import Path

import boto3
import pytest
from moto.server import DomainDispatcherApplication, create_backend_app
from werkzeug.serving import make_server

SCRIPT = Path(__file__).resolve().parent.parent / "bucket_script"


def load_script():
    """bucket_script as a module; it has no .py suffix, so it is loaded by path."""
    loader = SourceFileLoader("bucket_script", str(SCRIPT))
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader("bucket_script", loader))
    sys.modules["bucket_script"] = module  # before exec: dataclasses look the module up there
    loader.exec_module(module)
    return module


load_script()


class ObjectGets:
    """WSGI middleware that records each GET for an object: its query, Range and the bytes sent;
    and, in calls, every request but those to moto's own API, as (method, path)."""

    def __init__(self, app):
        self.app = app
        self.gets = []
        self.calls = []

    def __call__(self, environ, start_response):
        path = environ.get("PATH_INFO", "")
        if not path.startswith("/moto-api"):
            self.calls.append((environ["REQUEST_METHOD"], urllib.parse.unquote(path)))
        if environ["REQUEST_METHOD"] != "GET" or path.startswith("/moto-api") or path.count("/") < 2:
            return self.app(environ, start_response)
        body = b"".join(self.app(environ, start_response))
        self.gets.append({
            "key": urllib.parse.unquote(path.split("/", 2)[2]),
            "query": urllib.parse.parse_qs(environ.get("QUERY_STRING", "")),
            "range": environ.get("HTTP_RANGE"),
            "bytes": len(body),
        })
        return [body]


@pytest.fixture(scope="session")
def moto_server():
    app = ObjectGets(DomainDispatcherApplication(create_backend_app))
    srv = make_server("127.0.0.1", 0, app, threaded=True)
    thread = threading.Thread(target=srv.serve_forever, daemon=True)
    thread.start()
    yield f"http://127.0.0.1:{srv.server_port}", app
    srv.shutdown()


@pytest.fixture
def server(moto_server):
    return moto_server[0]


@pytest.fixture
def object_gets(moto_server):
    """The GETs for objects the server has answered in this test."""
    moto_server[1].gets.clear()
    return moto_server[1].gets


@pytest.fixture
def s3_calls(moto_server):
    """Every request the server has answered in this test, as (method, path)."""
    moto_server[1].calls.clear()
    return moto_server[1].calls


def _post(url, body=b""):
    request = urllib.request.Request(url, data=body, method="POST", headers={"Content-Type": "text/plain"})
    urllib.request.urlopen(request).read()


@pytest.fixture(autouse=True)
def bucket_settings(tmp_path, monkeypatch):
    """Isolate every test from the real BUCKET_* variables and bucket config file: its config
    file is tmp_path/bucket.yaml, if the test writes one."""
    for var in [v for v in os.environ if v.startswith("BUCKET_")]:
        monkeypatch.delenv(var)
    monkeypatch.setenv("BUCKET_CONFIG", str(tmp_path / "bucket.yaml"))
    return tmp_path / "bucket.yaml"


@pytest.fixture
def aws_home(tmp_path, monkeypatch):
    """Isolate boto3 from the real ~/.aws and AWS_* variables: a [default] profile with test keys."""
    for var in [v for v in os.environ if v.startswith(("AWS_", "MINTD_"))]:
        monkeypatch.delenv(var)
    (tmp_path / "credentials").write_text("[default]\naws_access_key_id = testing\naws_secret_access_key = testing\n")
    (tmp_path / "config").write_text("[default]\nregion = us-east-1\n")
    monkeypatch.setenv("AWS_SHARED_CREDENTIALS_FILE", str(tmp_path / "credentials"))
    monkeypatch.setenv("AWS_CONFIG_FILE", str(tmp_path / "config"))
    monkeypatch.setenv("AWS_EC2_METADATA_DISABLED", "true")
    monkeypatch.setenv("MINTD_CONFIG_DIR", str(tmp_path / "mintd"))  # no mintd here, unless a test writes one
    return tmp_path


@pytest.fixture
def endpoint(server, aws_home):
    """The server's URL, with its state wiped and auth off before and after each test."""
    _post(f"{server}/moto-api/reset")
    yield server
    _post(f"{server}/moto-api/reset-auth", b"inf")
    _post(f"{server}/moto-api/reset")


@pytest.fixture
def enable_auth(endpoint):
    """Call it to make the server check keys and IAM policies from then on."""
    return lambda: _post(f"{endpoint}/moto-api/reset-auth", b"0")


@pytest.fixture
def s3(endpoint):
    return boto3.client("s3", endpoint_url=endpoint, region_name="us-east-1")


@pytest.fixture
def bucket(s3):
    """A versioned bucket."""
    s3.create_bucket(Bucket="vers")
    s3.put_bucket_versioning(Bucket="vers", VersioningConfiguration={"Status": "Enabled"})
    return "vers"
