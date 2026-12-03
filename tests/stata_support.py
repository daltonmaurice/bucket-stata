"""Support for the Stata tests in run_all.do, which runs it with shell (not Stata's Python):

    python stata_support.py start SCRATCH    start moto, seed it, write SCRATCH/setup.do
    python stata_support.py auth SCRATCH on|off
    python stata_support.py stop SCRATCH     stop moto and delete SCRATCH

start needs SCRATCH/auto.dta (run_all.do saves it from sysuse auto), and puts each file
under SCRATCH/dta (run_all.do writes them) in the test bucket, at its path under dta. setup.do
sets the globals the tests use, among them BUCKET_UV: a wrapper around uv that gives
bucket_script test-only AWS settings (SCRATCH/aws) and no BUCKET_ variables, so the tests never
read the user's ~/.aws; and BUCKET_CONFIG, a config file that is not there until a test writes it.
"""

import hashlib
import os
import shutil
import signal
import socket
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

import boto3
import duckdb

ROOT = Path(__file__).resolve().parent.parent
WINDOWS = os.name == "nt"
VENV_BIN = ROOT / ".venv" / ("Scripts" if WINDOWS else "bin")

sys.path.insert(0, str(Path(__file__).resolve().parent))
from fixtures import BIG, CORE, SMALL, WIDE  # noqa: E402  the same fixtures as pytest

VERSIONS = (b"id,name\n1,old\n", b"id,name\n1,new\n2,new\n")  # files/versions.csv, oldest first
LONG_KEY = "long/" + "/".join(f"level-{i:02d}-" + "x" * 30 for i in range(8)) + "/the-file-name.dta"
ODD_NAME = "it's \"odd\" $x {y}.csv"
LINKED_ODD_NAME = "it's (odd), too.csv"  # odd, but safe in a {stata} link
CR_NAME = "x\rglobal S3INJECTED 1\r*.csv"  # would add a command to the result do-file, if written raw
MACRO_NAME = 'x`=filewrite(c(tmpdir)+"bucket-pwned.txt","1")\'$S3TMP.csv'  # would write a file, if expanded
# Keys a caller passes to bucket in compound quotes with macval(), as mintd use does: each must
# be read as it is, not expanded or cut short (run_all.do builds the same keys with char())
ANY_KEYS = ['keys/a"b.csv', "keys/a\\b.csv", "keys/a$S3TMP.csv", "keys/a\\`b'\\$c.csv", "keys/a\u2028b.csv",
            'keys/x`=filewrite(c(tmpdir)+"bucket-pwned2.txt","1")\'.csv']
# A key whose "' would end compound quotes, and whose rest would then run, in a Stata expression
# that held it as `"<key>"' != "" (run_all.do builds the same key with char())
QUOTE_KEY = 'quote/x"\' != "" | filewrite(c(tmpdir)+"bucket-pwned3.txt","1") > 0 | `"y.csv'
# 400,000 rows that take about 52 MB in Stata, more than set max_memory 32m allows
MANY = "SELECT i::INTEGER AS id, repeat('x', 120) || i::VARCHAR AS s FROM range(400000) t(i)"
# mixed/: with the .dta files run_all.do writes, a column x that is a number in some files and
# text in others, and columns that some files lack
MIXED_CSV = b"x,s,v\n1234567890123,f,1.5\n"


def start(scratch: Path) -> None:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    endpoint = f"http://127.0.0.1:{port}"
    detach = {"creationflags": 0x00000008 | 0x00000200} if WINDOWS else {"start_new_session": True}
    server = subprocess.Popen(
        [str(VENV_BIN / "moto_server"), "-H", "127.0.0.1", "-p", str(port)],
        stdin=subprocess.DEVNULL, stdout=open(scratch / "moto.log", "w"), stderr=subprocess.STDOUT, **detach,
    )
    (scratch / "moto.pid").write_text(str(server.pid))
    for _ in range(100):
        try:
            urllib.request.urlopen(endpoint + "/moto-api/").read()
            break
        except OSError:
            time.sleep(0.1)
    else:
        raise RuntimeError("moto server did not start")

    aws = scratch / "aws"
    aws.mkdir()
    (aws / "credentials").write_text(
        "[default]\naws_access_key_id = testing\naws_secret_access_key = testing\n"
        "[withendpoint]\naws_access_key_id = testing\naws_secret_access_key = testing\n"
        "[bad]\naws_access_key_id = AKIABADBADBADBADBAD0\naws_secret_access_key = wrong\n"
        "[mintd]\naws_access_key_id = testing\naws_secret_access_key = testing\n"
    )
    # A mintd set up for the moto server, so that bucket with no options reads through it
    (scratch / "mintd").mkdir()
    (scratch / "mintd" / "config.yaml").write_text(f"storage_endpoint: {endpoint}\n")
    (aws / "config").write_text(
        "[default]\nregion = us-east-1\n"
        f"[profile withendpoint]\nregion = us-east-1\nendpoint_url = {endpoint}\n"
        "[profile bad]\nregion = us-east-1\n"
        "[profile nokeys]\nregion = us-east-1\n"
    )
    env = {"AWS_CONFIG_FILE": aws / "config", "AWS_SHARED_CREDENTIALS_FILE": aws / "credentials",
           "AWS_EC2_METADATA_DISABLED": "true", "MINTD_CONFIG_DIR": scratch / "mintd"}
    uv = shutil.which("uv") or str(Path.home() / ".local" / "bin" / ("uv.exe" if WINDOWS else "uv"))
    test_uv = _wrapper(scratch / "uv-test", env, f'"{uv}"')
    failing_uv = _wrapper(scratch / "uv-offline", {}, None)
    silent_uv = _wrapper(scratch / "uv-silent", {}, None, silent=True)

    old_version = seed(endpoint, scratch)
    globals_ = {
        "S3ENDPOINT": endpoint, "S3TMP": scratch, "BUCKET_UV": test_uv, "S3UV_OFFLINE": failing_uv,
        "S3UV_SILENT": silent_uv,
        "S3SIZE_AUTO": (scratch / "auto.dta").stat().st_size, "S3LONGKEY": LONG_KEY,
        "S3AWS_CONFIG": aws / "config", "S3AWS_CREDENTIALS": aws / "credentials",
        "S3VERSION_OLD": old_version, "S3MD5_OLD": hashlib.md5(VERSIONS[0]).hexdigest(),
        "S3MD5_AUTO": hashlib.md5((scratch / "auto.dta").read_bytes()).hexdigest(),
        "BUCKET_CACHE": scratch / "cache",  # never the user's own cache
        "BUCKET_CONFIG": scratch / "bucket-config.yaml",  # never the user's own config file
    }
    (scratch / "setup.do").write_text("".join(f'global {k} `"{v}"\'\n' for k, v in globals_.items()))


def _wrapper(path: Path, env: dict, uv: str | None, silent: bool = False) -> Path:
    """A script that clears the AWS_ and BUCKET_ variables, sets env and runs uv with its arguments;
    with uv None, one that fails as uv does when it cannot download anything, or (silent)
    one that fails and prints nothing, as a program that is not uv might."""
    if WINDOWS:
        path = path.with_suffix(".cmd")
        lines = ["@echo off"] + [f"for /f \"delims==\" %%v in ('set {prefix} 2^>nul') do set \"%%v=\""
                                 for prefix in ("AWS_", "BUCKET_")]
        lines += [f'set "{k}={v}"' for k, v in env.items()]
        lines += [f"{uv} %*" if uv else "exit /b 1" if silent
                  else "echo error: Failed to fetch: https://pypi.org/simple/boto3/ 1>&2 & exit /b 2"]
    else:
        lines = ["#!/bin/sh", "for v in $(env | sed -n -E 's/^((AWS|BUCKET)_[A-Za-z0-9_]*)=.*/\\1/p'); do unset \"$v\"; done"]
        lines += [f"export {k}='{v}'" for k, v in env.items()]
        lines += [f'exec {uv} "$@"' if uv else "exit 1" if silent
                  else "echo 'error: Failed to fetch: https://pypi.org/simple/boto3/' >&2; exit 2"]
    path.write_text("\n".join(lines) + "\n")
    path.chmod(0o755)
    return path


def seed(endpoint: str, scratch: Path) -> str:
    """The fixtures. Bucket bucket-test keeps versions; bucket bucket-plain does not. Returns
    the S3 version of the older of the two versions of files/versions.csv."""
    auto = (scratch / "auto.dta").read_bytes()
    parquet = {}
    for name, sql, row_group_size in [("small", SMALL, None), ("big", BIG, 10_000), ("wide", WIDE, None),
                                      ("many", MANY, None)] + [(key, sql, None) for key, sql in CORE.items()]:
        path = scratch / "fixture.parquet"
        options = f", ROW_GROUP_SIZE {row_group_size}" if row_group_size else ""
        duckdb.execute(f"COPY ({sql}) TO '{path}' (FORMAT parquet{options})")
        parquet[name] = path.read_bytes()
        path.unlink()
    csv = b"id,name\n1,a\n2,b\n"
    client = boto3.client("s3", endpoint_url=endpoint, region_name="us-east-1",
                          aws_access_key_id="testing", aws_secret_access_key="testing")
    client.create_bucket(Bucket="bucket-test")
    client.put_bucket_versioning(Bucket="bucket-test", VersioningConfiguration={"Status": "Enabled"})
    client.create_bucket(Bucket="bucket-plain")
    for bucket, key, body in [
        ("bucket-test", "files/auto.dta", auto),
        ("bucket-test", "files/small.parquet", parquet["small"]),
        ("bucket-test", "files/big.parquet", parquet["big"]),
        ("bucket-test", "files/wide.parquet", parquet["wide"]),
        ("bucket-test", "files/many.parquet", parquet["many"]),
        *[("bucket-test", key, parquet[key]) for key in CORE],
        ("bucket-test", "core/readme.txt", b"not data\n"),
        ("bucket-test", "dtas/a.dta", auto),
        ("bucket-test", "dtas/b.dta", auto),
        *[("bucket-test", key, csv) for key in ANY_KEYS],
        ("bucket-test", "files/small.csv", csv),
        ("bucket-test", "files/notes.txt", b"not data\n"),
        ("bucket-test", "files/corrupt.dta", b"this is not a Stata dataset"),
        ("bucket-test", "one/only.dta", auto),
        ("bucket-test", "several/a.dta", auto),
        ("bucket-test", "several/b.csv", csv),
        ("bucket-test", "several/sub/c.parquet", parquet["small"]),
        ("bucket-test", "mixed/a.parquet", parquet["small"]),
        ("bucket-test", "mixed/c.csv", MIXED_CSV),
        ("bucket-test", "mixed/readme.txt", b"not data\n"),
        ("bucket-test", "quote/a.csv", csv),
        ("bucket-test", QUOTE_KEY, csv),
        *[("bucket-test", path.relative_to(scratch / "dta").as_posix(), path.read_bytes())
          for path in sorted((scratch / "dta").rglob("*")) if path.is_file()],
        ("bucket-test", "empty/", b""),
        ("bucket-test", "with space/my file.dta", auto),
        ("bucket-test", f"odd/{ODD_NAME}", csv),
        ("bucket-test", f"odd/{LINKED_ODD_NAME}", csv),
        ("bucket-test", "odd/plain.csv", csv),
        ("bucket-test", f"inject/{CR_NAME}", csv),
        ("bucket-test", "inject2/a.csv", csv),
        ("bucket-test", f"inject2/{CR_NAME}", csv),
        ("bucket-test", f"inject3/{MACRO_NAME}", csv),
        ("bucket-test", LONG_KEY, auto),
        ("bucket-plain", "auto.dta", auto),
    ]:
        client.put_object(Bucket=bucket, Key=key, Body=body)
    versions = [client.put_object(Bucket="bucket-test", Key="files/versions.csv", Body=body)["VersionId"]
                for body in VERSIONS]
    return versions[0]


def auth(scratch: Path, on: str) -> None:
    """Make the server check keys against its IAM users (on), or accept any key (off)."""
    endpoint = _setup_global(scratch, "S3ENDPOINT")
    request = urllib.request.Request(endpoint + "/moto-api/reset-auth", data=b"0" if on == "on" else b"inf",
                                     method="POST", headers={"Content-Type": "text/plain"})
    urllib.request.urlopen(request).read()


def stop(scratch: Path) -> None:
    pid = int((scratch / "moto.pid").read_text())
    try:
        os.kill(pid, signal.SIGTERM)
    except OSError:
        pass
    shutil.rmtree(scratch, ignore_errors=True)


def _setup_global(scratch: Path, name: str) -> str:
    for line in (scratch / "setup.do").read_text().splitlines():
        if line.startswith(f"global {name} "):
            return line.split('`"', 1)[1].rsplit("\"'", 1)[0]
    raise KeyError(name)


if __name__ == "__main__":
    command, scratch = sys.argv[1], Path(sys.argv[2])
    {"start": lambda: start(scratch), "stop": lambda: stop(scratch),
     "auth": lambda: auth(scratch, sys.argv[3])}[command]()
    print("stata_support: ok")
