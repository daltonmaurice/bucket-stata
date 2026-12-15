import hashlib
import io
import json
import ntpath
import os
import stat
import struct
import threading
import time
from pathlib import Path

import boto3
import botocore.exceptions as bx
import duckdb
import pytest
from botocore.stub import Stubber

import bucket_script as script  # loaded by conftest.py from ../bucket_script
from fixtures import BIG, CORE, NO_COLUMNS, SMALL, WIDE
from bucket_script import S3Object, BucketError, fetch, find, subset


def _fails(rc, *args, **kwargs):
    """find(*args, **kwargs) fails with return code rc and a one-line message; returns the message."""
    with pytest.raises(BucketError) as info:
        find(*args, **kwargs)
    assert info.value.rc == rc
    assert "\n" not in str(info.value)
    return str(info.value)


def _parquet(tmp_path, sql, row_group_size=None):
    """The bytes of a Parquet file holding the result of sql, written by DuckDB."""
    path = tmp_path / "fixture.parquet"
    options = f", ROW_GROUP_SIZE {row_group_size}" if row_group_size else ""
    duckdb.execute(f"COPY ({sql}) TO '{path}' (FORMAT parquet{options})")
    return path.read_bytes()


def _rows(path):
    return duckdb.execute("SELECT * FROM read_parquet(?)", [str(path)]).fetchall()


def _columns(path):
    return [row[0] for row in duckdb.execute("DESCRIBE SELECT * FROM read_parquet(?)", [str(path)]).fetchall()]




# ---- paths and formatting ----------------------------------------------------------


@pytest.mark.parametrize(
    "url, expected",
    [
        ("s3://b/k.dta", ("b", "k.dta")),
        ("S3://b/dir/sub/k.dta", ("b", "dir/sub/k.dta")),
        ("s3://b/dir/", ("b", "dir/")),
        ("s3://b", ("b", "")),
        ("s3://b/with space/a b.csv", ("b", "with space/a b.csv")),
    ],
)
def test_parse_url(url, expected):
    assert script.parse_url(url) == expected


@pytest.mark.parametrize("url", ["b/k.dta", "https://b/k.dta", "s3://", "s3:///k.dta"])
def test_parse_url_rejects(url):
    with pytest.raises(BucketError) as info:
        script.parse_url(url)
    assert info.value.rc == 198


@pytest.mark.parametrize(
    "n, text", [(0, "0 B"), (999, "999 B"), (1000, "1.0 KB"), (6086, "6.1 KB"), (1_234_567, "1.2 MB"),
                (999_999, "1.0 MB"), (4_469_131_000, "4.5 GB")],
)
def test_human_size(n, text):
    assert script.human_size(n) == text


def test_summary_lines():
    obj = S3Object("b", "x.parquet", 877_000_000, "3HL4kqtJ")
    assert script.summary_line(obj) == "bucket: s3://b/x.parquet (877.0 MB, S3 version 3HL4kqtJ)"
    part = script.Subset(fetched=41_300_000, columns=3, columns_in_file=41, rows=10)
    assert script.summary_line(obj, part) == \
        "bucket: s3://b/x.parquet (877.0 MB file, fetched 41.3 MB, 3 of 41 columns, S3 version 3HL4kqtJ)"
    assert script.summary_line(S3Object("b", "x.parquet", 512)) == "bucket: s3://b/x.parquet (512 B)"


def test_listing_links_rerun_with_the_same_command_and_options():
    files = [S3Object("b", "dir/a.parquet", 1500), S3Object("b", "dir/sub/it's (odd), name.parquet", 12)]
    lines = script.listing_smcl("s3://b/dir", files, False, "bucket x y using",
                               "where(\"x > 1\") endpoint(http://h:1) clear")
    assert lines == [
        '  {stata `"bucket x y using "s3://b/dir/a.parquet", where("x > 1") endpoint(http://h:1) clear"\':a.parquet}'
        + " " * 19 + "    1.5 KB",
        '  {stata `"bucket x y using "s3://b/dir/sub/it\'s (odd), name.parquet", where("x > 1") endpoint(http://h:1) clear"\''
        + ":sub/it's (odd), name.parquet}      12 B",
    ]


@pytest.mark.parametrize("name", [
    'z"\':z.csv} {stata `"display "EVIL"\"\':b.csv',  # ends the quotes and the link, then a link of its own
    "a$b.csv", "a`b'.csv", "a\\b.csv", "{a}.csv", "a\rb.csv", "a\nb.csv", "a\x7fb.csv",
])
def test_listing_shows_a_name_that_would_break_its_link_without_one(name):
    files = [S3Object("b", "d/plain.csv", 1), S3Object("b", f"d/{name}", 2)]
    plain, odd = script.listing_smcl("s3://b/d/", files, False, "bucket", "clear")
    assert plain.startswith('  {stata `"bucket "s3://b/d/plain.csv", clear"\':plain.csv}')
    assert odd.startswith("  " + script.smcl_text(name)) and odd.endswith("  2 B") and "{stata" not in odd


def test_listing_without_options_or_with_more_files():
    files = [S3Object("b", "a.dta", 1), S3Object("b", "b.dta", 2)]
    lines = script.listing_smcl("s3://b/", files, True, "bucket", "")
    assert lines[0].startswith('  {stata `"bucket "s3://b/a.dta""\':a.dta}')
    assert lines[-1] == "  (only the first 2 are listed)"


@pytest.mark.parametrize(
    "typed, condition",
    [
        ("\"state = 'CT'\"", "state = 'CT'"),
        ("state = 'CT'", "state = 'CT'"),
        ('`"state = "x" and "zip code" is null"\'', 'state = "x" and "zip code" is null'),
        ('"a" = "b"', '"a" = "b"'),            # two quoted column names: not one Stata string
        ('"zip code" is null', '"zip code" is null'),
        ("", ""),
    ],
)
def test_unquote_where(typed, condition):
    assert script.unquote_where(typed) == condition


def test_stata_local_writes_special_characters_with_char():
    assert script.stata_local("x", "") == "local x"
    assert script.stata_local("x", "plain") == 'local x : display "plain"'
    assert script.stata_local("x", 'a"b$c`d\\e\'f') == \
        'local x : display "a" char(34) "b" char(36) "c" char(96) "d" char(92) "e\'f"'
    long = script.stata_local("x", "y" * 1000)
    assert long.count('"') == 6  # three chunks of at most 400 characters


def test_stata_local_writes_control_characters_with_char():
    # a CR or LF left raw would end the line, and Stata would run the rest as a command
    assert script.stata_local("x", "a\rshell touch x\n*b\tc\x7f") == \
        'local x : display "a" char(13) "shell touch x" char(10) "*b" char(9) "c" char(127)'


def test_result_file_has_one_line_per_local_whatever_the_values_hold(tmp_path):
    evil = "s3://b/x\rshell touch PWNED\n*.csv"
    script.write_result(str(tmp_path / "res.do"), {
        "rc": 0, "url": evil, "dest": evil, "summary": evil, "msg": evil, "lines": [evil, evil]})
    lines = (tmp_path / "res.do").read_bytes().split(b"\n")
    assert lines[-1] == b"" and lines[-2] == script.RESULT_END.encode()  # the line the ado checks for
    assert len(lines) - 2 == 25  # 23 locals, and s3line1 and s3line2
    assert all(line.startswith(b"local s3") for line in lines[:-2])
    assert b"\r" not in b"".join(lines)


def test_request_and_result_files(tmp_path):
    (tmp_path / "req.txt").write_text("url=s3://b/k.parquet\nwhere=\"a = 'x=y'\"\nvars=\nopts= clear\n")
    assert script.read_request(str(tmp_path / "req.txt")) == \
        {"url": "s3://b/k.parquet", "where": "\"a = 'x=y'\"", "vars": "", "opts": " clear"}
    script.write_result(str(tmp_path / "res.do"), {"rc": 198, "msg": "bad {x}", "lines": ["one", "two"]})
    text = (tmp_path / "res.do").read_text()
    assert 'local s3rc : display "198"' in text
    assert 'local s3msg : display "bad {c -(}x{c )-}"' in text
    assert 'local s3nlines : display "2"' in text and 'local s3line2 : display "two"' in text
    assert text.endswith(script.RESULT_END + "\n")
    assert not (tmp_path / "res.do.part").exists()


def test_result_is_written_into_the_file_the_ado_made(tmp_path):
    # The ado makes the result file, empty, so that no one else can; the script writes into
    # that file (the same inode), not a new one renamed over it
    path = tmp_path / "res.do"
    path.write_text("")
    inode = path.stat().st_ino
    script.write_result(str(path), {"rc": 0})
    assert path.stat().st_ino == inode and path.read_text().endswith(script.RESULT_END + "\n")


@pytest.mark.skipif(os.name == "nt", reason="Windows has no such modes; its temp folder is the user's own")
def test_run_makes_the_run_folder_private(tmp_path):
    rundir = tmp_path / "bucket-St1.000001"
    rundir.mkdir(mode=0o755)
    os.chmod(rundir, 0o755)
    script.run({"rundir": str(rundir), "settings": "1", "g_cache": str(tmp_path / "cache")})
    assert stat.S_IMODE(rundir.stat().st_mode) == 0o700


# ---- the temp file mirrors the source ---------------------------------------------


def test_mirror_path_keeps_bucket_folders_and_name():
    assert script.mirror_path("/tmp/bucket/St1.000001", "b", "pub/data/final/x.parquet", windows=False) == \
        "/tmp/bucket/St1.000001/b/pub/data/final/x.parquet"
    # names that would leave the run folder or are empty are changed
    assert script.mirror_path("/r", "b", "a/../..//./x.dta", windows=False) == "/r/b/a/__/__/_/x.dta"
    # and so are ` and $, which Stata's loaders would expand as macros (`=...' runs code), and \,
    # which Stata reads as a folder separator
    assert script.mirror_path("/r", "b$", "a$b/x`=f()'\\y.csv", windows=False) == "/r/b_/a_b/x_=f()'_y.csv"
    # and ", which ends a quoted name (and with ' after it, compound quotes)
    assert script.mirror_path("/r", "b", 'a"\'/x"\' | f() | `"y.csv', windows=False) == "/r/b/a_'/x_' | f() | __y.csv"


def test_mirror_path_on_windows_changes_forbidden_characters():
    path = script.mirror_path("C:\\T\\bucket\\ST_1.tmp", "b", 'a:b/c?d/x<1>.csv', windows=True)
    assert path == "C:\\T\\bucket\\ST_1.tmp\\b\\a_b\\c_d\\x_1_.csv"


def test_mirror_path_on_windows_stays_under_max_path():
    rundir = "C:\\Users\\someone with a long name\\AppData\\Local\\Temp\\bucket\\ST_0b000001.tmp"
    key = "/".join(f"folder-{i:02d}-{'x' * 20}" for i in range(12)) + "/firms_2019.dta"
    path = script.mirror_path(rundir, "my-bucket", key, windows=True)
    assert len(path) + 9 <= 259  # boto3 downloads to the path plus ".xxxxxxxx"
    assert path.startswith(rundir + "\\my-bucket\\folder-00-")
    assert path.endswith("\\firms_2019.dta") and "~" in path
    assert len(script.mirror_path(rundir, "b", key, windows=False)) > 259  # elsewhere, no shortening


def test_mirror_path_shortens_a_very_long_file_name():
    name = "n" * 300 + ".parquet"
    path = script.mirror_path("/r", "b", f"d/{name}", windows=False)
    assert ntpath.basename(path).endswith(".parquet") and len(path.split("/")[-1]) == 200
    path = script.mirror_path("C:\\" + "r" * 150, "b", f"d/{name}", windows=True)
    assert len(path) + 9 <= 259 and path.endswith(".parquet")


# ---- finding files ---------------------------------------------------------------


def test_one_file_in_a_versioned_bucket(s3, bucket, endpoint):
    put = s3.put_object(Bucket=bucket, Key="d/x.dta", Body=b"12345")
    [obj], more = find("s3://vers/d/x.dta", endpoint=endpoint)
    assert (obj.bucket, obj.key, obj.size, obj.version_id) == ("vers", "d/x.dta", 5, put["VersionId"])
    assert obj.etag and obj.last_modified and not more


def test_version_is_empty_without_versioning(s3, endpoint):
    s3.create_bucket(Bucket="plain")
    s3.put_object(Bucket="plain", Key="x.csv", Body=b"a\n1\n")
    [obj], _ = find("s3://plain/x.csv", endpoint=endpoint)
    assert obj.version_id == "" and obj.size == 4


@pytest.mark.parametrize("url", ["s3://vers/one/", "s3://vers/one"])
def test_folder_with_one_file_gives_that_file(s3, bucket, endpoint, url):
    s3.put_object(Bucket=bucket, Key="one/", Body=b"")  # a folder marker is not a file
    put = s3.put_object(Bucket=bucket, Key="one/only.parquet", Body=b"abc")
    [obj], more = find(url, endpoint=endpoint)
    assert (obj.key, obj.size, obj.version_id) == ("one/only.parquet", 3, put["VersionId"]) and not more


def test_folder_with_several_files_lists_them_all(s3, bucket, endpoint):
    for key in ["many/b.csv", "many/a.dta", "many/sub/c.parquet", "many/", "manyother/x.dta"]:
        s3.put_object(Bucket=bucket, Key=key, Body=b"xy")
    files, more = find("s3://vers/many", endpoint=endpoint)
    assert [f.key for f in files] == ["many/a.dta", "many/b.csv", "many/sub/c.parquet"]
    assert [f.size for f in files] == [2, 2, 2] and not more


def test_folder_listing_is_capped(s3, bucket, endpoint, monkeypatch):
    monkeypatch.setattr(script, "LIST_LIMIT", 2)
    for key in ["f/1.dta", "f/2.dta", "f/3.dta"]:
        s3.put_object(Bucket=bucket, Key=key, Body=b"x")
    files, more = find("s3://vers/f/", endpoint=endpoint)
    assert len(files) == 2 and more


def test_bucket_root_is_a_folder(s3, bucket, endpoint):
    s3.put_object(Bucket=bucket, Key="top.dta", Body=b"x")
    [obj], _ = find("s3://vers", endpoint=endpoint)
    assert obj.key == "top.dta"


def test_key_with_spaces(s3, bucket, endpoint):
    s3.put_object(Bucket=bucket, Key="with space/my file.dta", Body=b"abc")
    [obj], _ = find("s3://vers/with space/my file.dta", endpoint=endpoint)
    assert obj.size == 3


def test_missing_key_folder_and_bucket_are_601(s3, bucket, endpoint):
    s3.put_object(Bucket=bucket, Key="empty/", Body=b"")
    assert _fails(601, "s3://vers/nope.dta", endpoint=endpoint) == "file s3://vers/nope.dta not found"
    _fails(601, "s3://vers/empty/", endpoint=endpoint)
    _fails(601, "s3://vers/nothing/", endpoint=endpoint)
    assert "no bucket nosuch" in _fails(601, "s3://nosuch/x.dta", endpoint=endpoint)


# ---- downloading whole files -----------------------------------------------------------


def test_fetch_downloads_the_version_found(s3, bucket, endpoint, tmp_path):
    s3.put_object(Bucket=bucket, Key="x.csv", Body=b"first")
    [obj], _ = find("s3://vers/x.csv", endpoint=endpoint)
    s3.put_object(Bucket=bucket, Key="x.csv", Body=b"second, newer")
    fetch(obj, str(tmp_path / "x.csv"), endpoint=endpoint)
    assert (tmp_path / "x.csv").read_bytes() == b"first"


def test_fetch_failure_is_a_bucketerror(s3, bucket, endpoint, tmp_path):
    with pytest.raises(BucketError) as info:
        fetch(S3Object("vers", "gone.dta", 1), str(tmp_path / "x.dta"), endpoint=endpoint)
    assert info.value.rc == 601
    assert not (tmp_path / "x.dta").exists()


# ---- reading part of a Parquet file ------------------------------------------------------


def test_a_column_subset_fetches_far_less_than_the_file(s3, bucket, endpoint, tmp_path, object_gets):
    s3.put_object(Bucket=bucket, Key="big.parquet", Body=_parquet(tmp_path, BIG, row_group_size=10_000))
    [obj], _ = find("s3://vers/big.parquet", endpoint=endpoint)
    object_gets.clear()
    part = subset(obj, str(tmp_path / "out.parquet"), ["zip"], "", endpoint=endpoint)

    served = sum(get["bytes"] for get in object_gets)
    assert part.fetched == served  # what bucket reports is what the server sent
    # exactly the zip column's chunks in all 10 row groups, plus one read of the footer
    chunks = duckdb.execute(
        "SELECT sum(total_compressed_size) FROM parquet_metadata(?) WHERE path_in_schema = 'zip'",
        [str(tmp_path / "fixture.parquet")]).fetchone()[0]
    footer_reads = [get for get in object_gets if get["range"].endswith(f"-{obj.size - 1}")]
    assert len(footer_reads) == 1 and served == chunks + footer_reads[0]["bytes"], (served, chunks)
    assert served < obj.size / 5, (served, obj.size)
    assert all(get["range"] and get["query"]["versionId"] == [obj.version_id] for get in object_gets)
    assert (part.columns, part.columns_in_file, part.rows) == (1, 4, 100_000)
    assert _columns(tmp_path / "out.parquet") == ["zip"]


def test_where_skips_row_groups_that_cannot_match(s3, bucket, endpoint, tmp_path, object_gets):
    s3.put_object(Bucket=bucket, Key="big.parquet", Body=_parquet(tmp_path, BIG, row_group_size=10_000))
    [obj], _ = find("s3://vers/big.parquet", endpoint=endpoint)
    everything = subset(obj, str(tmp_path / "all.parquet"), ["note"], "", endpoint=endpoint)
    object_gets.clear()
    ct = subset(obj, str(tmp_path / "ct.parquet"), ["note"], "state = 'CT'", endpoint=endpoint)
    assert ct.rows == 20_000
    assert ct.fetched == sum(get["bytes"] for get in object_gets)
    # 2 of 10 row groups hold CT; each GET for column chunks covers one row group
    assert ct.fetched < everything.fetched * 0.35, (ct.fetched, everything.fetched)


def test_subset_reads_the_version_the_lookup_saw(s3, bucket, endpoint, tmp_path, object_gets):
    s3.put_object(Bucket=bucket, Key="x.parquet", Body=_parquet(tmp_path, SMALL))
    [obj], _ = find("s3://vers/x.parquet", endpoint=endpoint)
    s3.put_object(Bucket=bucket, Key="x.parquet",
                  Body=_parquet(tmp_path, "SELECT 10 AS x, 'new' AS s, 0.0 AS v, 1 AS extra"))
    object_gets.clear()
    part = subset(obj, str(tmp_path / "out.parquet"), ["x", "s"], "", endpoint=endpoint)
    assert _rows(tmp_path / "out.parquet") == [(1, "a"), (2, "b"), (3, "c")]
    assert part.columns_in_file == 3
    assert {tuple(get["query"]["versionId"]) for get in object_gets} == {(obj.version_id,)}


def test_subset_notices_a_file_replaced_in_a_bucket_without_versions(s3, endpoint, tmp_path):
    s3.create_bucket(Bucket="plain")
    s3.put_object(Bucket="plain", Key="x.parquet", Body=_parquet(tmp_path, SMALL))
    [obj], _ = find("s3://plain/x.parquet", endpoint=endpoint)
    s3.put_object(Bucket="plain", Key="x.parquet", Body=_parquet(tmp_path, "SELECT 10 AS x"))
    with pytest.raises(BucketError) as info:
        subset(obj, str(tmp_path / "out.parquet"), ["x"], "", endpoint=endpoint)
    assert info.value.rc == 672 and "changed while it was being read" in str(info.value)


@pytest.mark.parametrize(
    "columns, where, rows, names",
    [
        (["s"], "", [("a",), ("b",), ("c",)], ["s"]),                   # varlist alone
        ([], "x >= 2", [(2, "b", None), (3, "c", 7.0)], ["x", "s", "v"]),  # where() alone
        (["s", "x"], "v IS NULL OR x = 3", [("b", 2), ("c", 3)], ["s", "x"]),  # both, in varlist order
        (["s"], '"x" = 1', [("a",)], ["s"]),                           # a quoted column name
        (["s", "s"], "", [("a",), ("b",), ("c",)], ["s"]),              # a name twice
    ],
)
def test_subset_selects_columns_and_rows(s3, bucket, endpoint, tmp_path, columns, where, rows, names):
    s3.put_object(Bucket=bucket, Key="x.parquet", Body=_parquet(tmp_path, SMALL))
    [obj], _ = find("s3://vers/x.parquet", endpoint=endpoint)
    part = subset(obj, str(tmp_path / "out.parquet"), columns, where, endpoint=endpoint)
    assert _rows(tmp_path / "out.parquet") == rows
    assert _columns(tmp_path / "out.parquet") == names
    assert part.rows == len(rows)


def test_no_matching_rows_leaves_one_missing_row_to_drop(s3, bucket, endpoint, tmp_path):
    s3.put_object(Bucket=bucket, Key="x.parquet", Body=_parquet(tmp_path, SMALL))
    [obj], _ = find("s3://vers/x.parquet", endpoint=endpoint)
    part = subset(obj, str(tmp_path / "out.parquet"), ["x", "s"], "x > 100", endpoint=endpoint)
    assert part.rows == 0 and _rows(tmp_path / "out.parquet") == []  # the result itself has no rows
    # import parquet cannot read a file with no rows: finalize writes one missing row, to drop
    ready = script.finalize(str(tmp_path / "out.parquet"), str(tmp_path / "fixed.parquet"), obj.url)
    assert ready.emptyrow and ready.rows == 0 and ready.path == str(tmp_path / "fixed.parquet")
    assert _rows(ready.path) == [(None, None)]
    assert duckdb.execute("DESCRIBE SELECT * FROM read_parquet(?)", [ready.path]).fetchall()[0][:2] \
        == ("x", "INTEGER")


@pytest.mark.parametrize(
    "columns, where, rc, text",
    [
        ([], "x = = 1", 198, "where(): Parser Error"),
        ([], "x = 'not a number'", 198, "where(): Conversion Error"),
        ([], "nope > 1", 111, 'where(): Binder Error: Referenced column "nope" not found'),
        (["x", "nope"], "", 111, "variable nope not found in s3://vers/x.parquet"),
    ],
)
def test_subset_failures_are_one_line(s3, bucket, endpoint, tmp_path, columns, where, rc, text):
    s3.put_object(Bucket=bucket, Key="x.parquet", Body=_parquet(tmp_path, SMALL))
    [obj], _ = find("s3://vers/x.parquet", endpoint=endpoint)
    with pytest.raises(BucketError) as info:
        subset(obj, str(tmp_path / "out.parquet"), columns, where, endpoint=endpoint)
    assert info.value.rc == rc and str(info.value).startswith(text) and "\n" not in str(info.value)


def test_subset_of_a_file_that_is_not_parquet(s3, bucket, endpoint, tmp_path):
    s3.put_object(Bucket=bucket, Key="x.parquet", Body=b"not parquet at all")
    [obj], _ = find("s3://vers/x.parquet", endpoint=endpoint)
    with pytest.raises(BucketError) as info:
        subset(obj, str(tmp_path / "out.parquet"), ["x"], "", endpoint=endpoint)
    assert info.value.rc == 610 and "is not a Parquet file that can be read" in str(info.value)


def test_subset_without_duckdb_says_what_is_missing(monkeypatch, tmp_path):
    monkeypatch.setitem(__import__("sys").modules, "duckdb", None)
    with pytest.raises(BucketError) as info:
        subset(S3Object("b", "x.parquet", 1), str(tmp_path / "x.parquet"), ["x"], "")
    assert info.value.rc == 199 and "duckdb and fsspec" in str(info.value)


# ---- a whole request -----------------------------------------------------------------


def _request(tmp_path, endpoint, **fields):
    request = {"endpoint": endpoint, "rundir": str(tmp_path / "run"), "parquet_ok": "1",
               "usingform": "0", "vars": "", "where": "", "opts": "", "g_cache": str(tmp_path / "cache")}
    request.update(fields)
    return request


def test_run_puts_the_file_at_the_mirrored_path(s3, bucket, endpoint, tmp_path):
    s3.put_object(Bucket=bucket, Key="pub/d/x.parquet", Body=_parquet(tmp_path, SMALL))
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/pub/d/x.parquet", usingform="1", vars="s",
                                where="\"x < 3\""))
    assert result["rc"] == 0 and result["dest"] == str(tmp_path / "run" / "vers" / "pub" / "d" / "x.parquet")
    assert _rows(result["dest"]) == [("a",), ("b",)]
    assert result["summary"].startswith("bucket: s3://vers/pub/d/x.parquet (") and "1 of 3 columns" in result["summary"]
    assert result["fetched"] == result["size"] and result["emptyrow"] == 0  # a small file: fetched once


@pytest.mark.parametrize(
    "key, fields, rc, text",
    [
        ("x.dta", {"where": "x > 1"}, 198, "where() works only with .parquet files"),
        ("x.csv", {"vars": "a", "usingform": "1"}, 198, "is a CSV file, which the bucket command reads whole"),
        ("x.csv", {"where": "a > 1"}, 198, "is a CSV file, which the bucket command reads whole"),
        ("x.txt", {}, 198, "it reads .dta, .parquet and .csv files"),
        ("x.parquet", {"parquet_ok": "0"}, 199, "ssc install pq"),
    ],
)
def test_run_refuses_before_downloading(s3, bucket, endpoint, tmp_path, object_gets, key, fields, rc, text):
    s3.put_object(Bucket=bucket, Key=key, Body=b"x")
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, endpoint, url=f"s3://vers/{key}", **fields))
    assert info.value.rc == rc and text in str(info.value)
    assert object_gets == [] and not (tmp_path / "run").exists()


def test_run_lists_a_folder_with_links_that_keep_the_varlist_and_options(s3, bucket, endpoint, tmp_path):
    # a folder with no .dta, .parquet or .csv file, which a varlist cannot read as one
    for key in ["f/a.txt", "f/b.txt"]:
        s3.put_object(Bucket=bucket, Key=key, Body=b"x")
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/f", usingform="1", vars="x s",
                                opts=" clear"))
    assert result["rc"] == 198 and result["msg"] == "s3://vers/f/ holds 2 files: click one above, or give the path to one"
    assert result["lines"][0].startswith('  {stata `"bucket x s using "s3://vers/f/a.txt", clear"\':a.txt}')
    assert result["lines"][2] == "  (2 files, 2 B in all)" and len(result["lines"]) == 3  # no Parquet: no example


def test_main_writes_a_result_whatever_happens(tmp_path, monkeypatch):
    (tmp_path / "req.txt").write_text("url=not-s3\n")
    assert script.main(["bucket_script", str(tmp_path / "req.txt"), str(tmp_path / "res.do")]) == 0
    assert "is not an S3 path" in (tmp_path / "res.do").read_text()
    monkeypatch.setattr(script, "run", lambda request: 1 / 0)
    script.main(["bucket_script", str(tmp_path / "req.txt"), str(tmp_path / "res2.do")])
    assert 'local s3rc : display "7102"' in (tmp_path / "res2.do").read_text()
    assert "ZeroDivisionError" in (tmp_path / "res2.do").read_text()

    def two_lines(request):
        raise RuntimeError("one\ntwo")

    monkeypatch.setattr(script, "run", two_lines)  # the message of a bug is one line too
    script.main(["bucket_script", str(tmp_path / "req.txt"), str(tmp_path / "res3.do")])
    assert 'local s3msg : display "bucket failed: RuntimeError: one two"' in (tmp_path / "res3.do").read_text()


# ---- version(), md5() and the cache -------------------------------------------------------


def _md5(data):
    return hashlib.md5(data).hexdigest()


def _cache_files(tmp_path):
    """Every file under the test's cache folder, temp files included, but not bucket's markers."""
    return sorted(p for p in (tmp_path / "cache").rglob("*") if p.is_file() and p.name != script.CACHE_MARKER)


@pytest.mark.parametrize("typed, md5", [("", ""), (" 0CC175B9C0F1B6A831C399E269772661 ", "0cc175b9c0f1b6a831c399e269772661")])
def test_parse_md5(typed, md5):
    assert script.parse_md5(typed) == md5


@pytest.mark.parametrize("typed", ["abc", "0cc175b9c0f1b6a831c399e269772661-2", "g" * 32])
def test_parse_md5_rejects(typed):
    with pytest.raises(BucketError) as info:
        script.parse_md5(typed)
    assert info.value.rc == 198 and "is not an md5" in str(info.value)


def test_cache_dir(monkeypatch, tmp_path):
    monkeypatch.setenv("HOME", str(tmp_path))
    assert script.cache_dir("", windows=False) == str(tmp_path / ".cache" / "bucket")
    assert script.cache_dir("~/elsewhere") == str(tmp_path / "elsewhere")
    monkeypatch.chdir(tmp_path)
    assert script.cache_dir("relative") == os.path.join(os.getcwd(), "relative")
    monkeypatch.setenv("LOCALAPPDATA", "C:\\Users\\me\\AppData\\Local")
    assert script.cache_dir("", windows=True) == "C:\\Users\\me\\AppData\\Local\\bucket"


def test_cache_path_is_unique_to_bucket_key_and_version():
    path = script.cache_path("/c", "b", "pub/d/x.dta", "v1", windows=False)
    cache_id = path.split("/")[2]
    assert path == f"/c/{cache_id}/b/pub/d/x.dta" and script.CACHE_ID.fullmatch(cache_id)
    others = [("b", "pub/d/x.dta", "v2"), ("b2", "pub/d/x.dta", "v1"), ("b", "pub/d/y.dta", "v1"),
              ("b", "pub/d/__/x.dta", "v1")]
    paths = {path} | {script.cache_path("/c", *args, windows=False) for args in others}
    assert len(paths) == 5
    # a key that mirror_path writes as another one (.. becomes __) still has a folder of its own
    assert script.cache_path("/c", "b", "pub/d/../x.dta", "v1", windows=False) not in paths
    # and a key cannot reach outside it
    path = script.cache_path("/c", "b", "../../../etc/x.dta", "v1", windows=False)
    assert path == f"/c/{path.split('/')[2]}/b/__/__/__/etc/x.dta"


def test_cache_path_on_windows_leaves_room_for_the_temp_file():
    cachedir = "C:\\Users\\someone with a long name\\AppData\\Local\\bucket"
    key = "/".join(f"folder-{i:02d}-{'x' * 20}" for i in range(12)) + "/x.dta"
    path = script.cache_path(cachedir, "my-bucket", key, "001794322702037728778-huLnpezVIV", windows=True)
    temp = ntpath.join(ntpath.dirname(path), "~abcdefgh.part.12345678")  # as mkstemp, then boto3, name it
    assert path.startswith(cachedir + "\\") and path.endswith("\\x.dta") and "~" in path  # folders shortened
    assert len(temp) <= 259


def test_version_reads_that_version(s3, bucket, endpoint, tmp_path, object_gets):
    old = s3.put_object(Bucket=bucket, Key="d/x.csv", Body=b"a\nold\n")["VersionId"]
    s3.put_object(Bucket=bucket, Key="d/x.csv", Body=b"a\nnew, longer\n")
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/d/x.csv", version=old))
    assert (result["version"], result["size"]) == (old, 6)
    assert Path(result["dest"]).read_bytes() == b"a\nold\n"
    assert [get["query"]["versionId"] for get in object_gets] == [[old]]
    assert result["summary"] == f"bucket: s3://vers/d/x.csv (6 B, S3 version {old})"


@pytest.mark.parametrize("case", ["no such version", "bucket without versions", "delete marker"])
def test_a_version_that_is_not_there_is_601(s3, bucket, endpoint, tmp_path, case):
    s3.put_object(Bucket=bucket, Key="x.csv", Body=b"a\n1\n")
    url, version = "s3://vers/x.csv", "3sL4kqtJlcpXroDTDmJ2rmSdB6Gq9rL2"
    if case == "bucket without versions":
        s3.create_bucket(Bucket="plain")
        s3.put_object(Bucket="plain", Key="x.csv", Body=b"a\n1\n")
        url = "s3://plain/x.csv"
    if case == "delete marker":
        version = s3.delete_object(Bucket=bucket, Key="x.csv")["VersionId"]
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, endpoint, url=url, version=version))
    assert info.value.rc == 601 and str(info.value) == f"file {url} not found at S3 version {version}"


def test_version_needs_the_path_of_one_file(s3, bucket, endpoint, tmp_path, s3_calls):
    for url in ("s3://vers/d/", "s3://vers"):
        with pytest.raises(BucketError) as info:
            script.run(_request(tmp_path, endpoint, url=url, version="v1"))
        assert info.value.rc == 198 and "version() needs the path of one file" in str(info.value)
    assert s3_calls == []
    # a folder named without its slash is a folder too
    s3.put_object(Bucket=bucket, Key="d/only.csv", Body=b"a\n1\n")
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, endpoint, url="s3://vers/d", version="v1"))
    assert info.value.rc == 198 and str(info.value) == "version() needs the path of one file, and s3://vers/d is a folder"


def _stubbed(monkeypatch):
    """An S3 client whose answers the test gives, which run() then uses."""
    client = boto3.client("s3", region_name="us-east-1", aws_access_key_id="x", aws_secret_access_key="x")
    stub = Stubber(client)
    stub.activate()
    monkeypatch.setattr(script, "make_client", lambda *args: client)
    return stub


@pytest.mark.parametrize("answered, text", [({}, "no version"), ({"VersionId": "null"}, "version null"),
                                            ({"VersionId": "other"}, "version other")])
def test_a_server_that_sends_another_version_is_601_and_nothing_is_cached(monkeypatch, aws_home, tmp_path,
                                                                           answered, text):
    # as a store that ignores versionId does: it sends its own object, which is not that version
    stub = _stubbed(monkeypatch)
    stub.add_response("head_object", {"ContentLength": 5, "ETag": '"e"', **answered},
                      {"Bucket": "b", "Key": "x.csv", "VersionId": "v1"})
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, "http://store", url="s3://b/x.csv", version="v1", cache="1"))
    assert info.value.rc == 601
    assert str(info.value) == f"file s3://b/x.csv not found at S3 version v1: the server answered with {text}"
    stub.assert_no_pending_responses()  # and nothing downloaded
    assert _cache_files(tmp_path) == [] and not (tmp_path / "run").exists()


def test_a_400_for_a_version_says_what_s3_refused(monkeypatch, aws_home, tmp_path):
    # A HEAD's 400 has no body, and expired credentials give one too: the GET's error says which
    stub = _stubbed(monkeypatch)
    stub.add_client_error("head_object", "400", "Bad Request", 400)
    stub.add_client_error("get_object", "ExpiredToken", "The provided token has expired.", 400)
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, "http://store", url="s3://b/x.csv", version="v1"))
    assert info.value.rc == 672 and "S3 rejected the AWS credentials (ExpiredToken)" in str(info.value)
    # AWS's answer for a version in a bucket without versions
    stub.add_client_error("head_object", "400", "Bad Request", 400)
    stub.add_client_error("get_object", "InvalidArgument", "Invalid version id specified", 400)
    stub.add_response("list_objects_v2", {"KeyCount": 0})
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, "http://store", url="s3://b/x.csv", version="v1"))
    assert info.value.rc == 601 and str(info.value) == "file s3://b/x.csv not found at S3 version v1"


def test_md5_that_matches(s3, bucket, endpoint, tmp_path):
    s3.put_object(Bucket=bucket, Key="x.csv", Body=b"a\n1\n")
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/x.csv", md5=_md5(b"a\n1\n").upper()))
    assert result["rc"] == 0 and Path(result["dest"]).read_bytes() == b"a\n1\n"


@pytest.mark.parametrize("cache", ["0", "1"])
def test_md5_mismatch_deletes_the_file_and_caches_nothing(s3, bucket, endpoint, tmp_path, cache):
    put = s3.put_object(Bucket=bucket, Key="d/x.csv", Body=b"a\n1\n")
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, endpoint, url="s3://vers/d/x.csv", md5="0" * 32, cache=cache))
    assert info.value.rc == 639
    md5 = _md5(b"a\n1\n")
    assert str(info.value) == (f"s3://vers/d/x.csv at S3 version {put['VersionId']} does not match md5({'0' * 32}): "
                               f"its md5 is {md5}, so it was deleted")
    assert not (tmp_path / "run" / "vers" / "d" / "x.csv").exists()
    assert _cache_files(tmp_path) == []


def test_md5_with_part_of_a_parquet_file_is_198(s3, bucket, endpoint, tmp_path, object_gets):
    s3.put_object(Bucket=bucket, Key="x.parquet", Body=_parquet(tmp_path, SMALL))
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, endpoint, url="s3://vers/x.parquet", usingform="1", vars="x", md5="0" * 32))
    assert info.value.rc == 198 and "md5() checks a whole file" in str(info.value)
    assert object_gets == []


def test_a_cache_hit_fetches_nothing(s3, bucket, endpoint, tmp_path, s3_calls):
    put = s3.put_object(Bucket=bucket, Key="d/x.dta", Body=b"12345")
    request = _request(tmp_path, endpoint, url="s3://vers/d/x.dta", cache="1")
    s3_calls.clear()
    first = script.run(request)
    assert (first["cached"], first["fetched"]) == (0, 5) and ("GET", "/vers/d/x.dta") in s3_calls
    assert first["dest"] == script.cache_path(str(tmp_path / "cache"), "vers", "d/x.dta", put["VersionId"], endpoint=endpoint)
    # the latest version, cached: S3 is asked which version that is, and sends nothing
    s3_calls.clear()
    second = script.run(request)
    assert s3_calls == [("HEAD", "/vers/d/x.dta")]
    assert (second["cached"], second["fetched"], second["size"], second["dest"]) == (1, 0, 5, first["dest"])
    assert second["summary"] == f"bucket: s3://vers/d/x.dta (5 B, S3 version {put['VersionId']}, from the cache)"
    # a version, cached: no request at all (even with an unknown profile, which would fail if S3 were called)
    s3_calls.clear()
    third = script.run(dict(request, version=put["VersionId"], profile="nosuch"))
    assert s3_calls == []
    assert (third["cached"], third["size"], third["version"], third["dest"]) == (1, 5, put["VersionId"], first["dest"])
    assert not (tmp_path / "run").exists() and Path(first["dest"]).read_bytes() == b"12345"
    # a different endpoint misses the cache (no cross-endpoint cache poisoning)
    with pytest.raises(BucketError) as info:
        script.run(dict(request, version=put["VersionId"], endpoint="http://127.0.0.1:1"))
    assert info.value.rc == 677


def test_a_cached_file_is_read_only(s3, bucket, endpoint, tmp_path):
    s3.put_object(Bucket=bucket, Key="x.dta", Body=b"12345")
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/x.dta", cache="1"))
    assert not os.stat(result["dest"]).st_mode & (stat.S_IWUSR | stat.S_IWGRP | stat.S_IWOTH)


@pytest.mark.skipif(os.name == "nt", reason="POSIX modes")
def test_only_the_user_can_read_the_cache(s3, bucket, endpoint, tmp_path):
    put = s3.put_object(Bucket=bucket, Key="d/x.dta", Body=b"12345")
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/d/x.dta", cache="1"))
    cache_id = script.cache_id("vers", "d/x.dta", put["VersionId"], endpoint=endpoint)
    assert stat.S_IMODE(os.stat(tmp_path / "cache").st_mode) == 0o700  # the cache folder bucket made
    assert stat.S_IMODE(os.stat(tmp_path / "cache" / cache_id).st_mode) == 0o700
    assert stat.S_IMODE(os.stat(result["dest"]).st_mode) == 0o400
    # a cache folder that was already there, chosen with BUCKET_CACHE, is left as it was
    (tmp_path / "shared").mkdir(mode=0o755)
    os.chmod(tmp_path / "shared", 0o755)
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/d/x.dta", cache="1", g_cache=str(tmp_path / "shared")))
    assert stat.S_IMODE(os.stat(tmp_path / "shared").st_mode) == 0o755
    assert stat.S_IMODE(os.stat(tmp_path / "shared" / cache_id).st_mode) == 0o700


def test_the_cache_never_serves_a_partial_file(s3, bucket, endpoint, tmp_path, monkeypatch, object_gets):
    put = s3.put_object(Bucket=bucket, Key="x.dta", Body=b"0123456789")
    request = _request(tmp_path, endpoint, url="s3://vers/x.dta", cache="1")
    path = Path(script.cache_path(str(tmp_path / "cache"), "vers", "x.dta", put["VersionId"], endpoint=endpoint))
    real_download = script.download

    dests = []

    def dropped(client, obj, dest):  # half the file arrives, then the connection drops
        dests.append(Path(dest))
        Path(dest).write_bytes(b"01234")
        raise ConnectionResetError("connection reset by peer")

    monkeypatch.setattr(script, "download", dropped)
    with pytest.raises(BucketError) as info:
        script.run(request)
    assert "connection reset by peer" in str(info.value)
    # it downloaded to another name in the same folder, and left neither that nor the file
    [dest] = dests
    assert dest.parent == path.parent and dest != path
    assert _cache_files(tmp_path) == []
    # a session killed mid-download leaves its temp file, which is never taken for the file
    (path.parent / "~a1b2c3d4.part").write_bytes(b"01234")
    monkeypatch.setattr(script, "download", real_download)
    object_gets.clear()
    result = script.run(request)
    assert result["cached"] == 0 and len(object_gets) == 1 and path.read_bytes() == b"0123456789"


def test_two_sessions_caching_one_file_at_once(s3, bucket, endpoint, tmp_path, monkeypatch):
    body = b"x" * 100_000
    s3.put_object(Bucket=bucket, Key="x.dta", Body=body)
    request = _request(tmp_path, endpoint, url="s3://vers/x.dta", cache="1")
    both = threading.Barrier(2, timeout=30)
    real_download = script.download

    dests = []

    def together(client, obj, dest):  # both have their download before either puts it in place
        dests.append(dest)
        real_download(client, obj, dest)
        both.wait()

    monkeypatch.setattr(script, "download", together)
    results = {}
    threads = [threading.Thread(target=lambda i=i: results.update({i: script.run(dict(request))})) for i in range(2)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    assert [results[i]["cached"] for i in range(2)] == [0, 0] and results[0]["dest"] == results[1]["dest"]
    assert len(set(dests)) == 2 and results[0]["dest"] not in dests
    assert _cache_files(tmp_path) == [Path(results[0]["dest"])] and Path(results[0]["dest"]).read_bytes() == body


def test_a_dta_read_with_a_varlist_caches_the_whole_file(s3, bucket, endpoint, tmp_path):
    # Stata's use applies the varlist; the download is the whole file, so the cache keeps it
    put = s3.put_object(Bucket=bucket, Key="x.dta", Body=b"12345")
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/x.dta", cache="1", usingform="1", vars="make"))
    assert result["cached"] == 0 and result["dest"] == script.cache_path(str(tmp_path / "cache"), "vers", "x.dta", put["VersionId"], endpoint=endpoint)
    assert script.run(_request(tmp_path, endpoint, url="s3://vers/x.dta", cache="1", usingform="1", vars="price"))["cached"] == 1


def test_a_file_without_a_version_is_not_cached(s3, endpoint, tmp_path):
    s3.create_bucket(Bucket="plain")
    s3.put_object(Bucket="plain", Key="x.dta", Body=b"12345")
    result = script.run(_request(tmp_path, endpoint, url="s3://plain/x.dta", cache="1"))
    assert (result["cached"], result["version"]) == (0, "") and result["dest"] == str(tmp_path / "run" / "plain" / "x.dta")
    assert _cache_files(tmp_path) == []


def test_md5_is_checked_on_a_cache_hit_too(s3, bucket, endpoint, tmp_path):
    put = s3.put_object(Bucket=bucket, Key="x.dta", Body=b"12345")
    request = _request(tmp_path, endpoint, url="s3://vers/x.dta", cache="1", version=put["VersionId"])
    path = script.run(request)["dest"]
    assert script.run(dict(request, md5=_md5(b"12345")))["cached"] == 1
    with pytest.raises(BucketError) as info:
        script.run(dict(request, md5="0" * 32))
    assert info.value.rc == 639 and not os.path.exists(path)


def test_clear_cache_deletes_only_what_bucket_put_there(s3, bucket, endpoint, tmp_path):
    for key in ("a.dta", "d/b.csv"):
        s3.put_object(Bucket=bucket, Key=key, Body=b"12345")
        script.run(_request(tmp_path, endpoint, url=f"s3://vers/{key}", cache="1"))
    cache = tmp_path / "cache"
    (cache / "notes.txt").write_text("not bucket's")
    (cache / "project").mkdir()
    (cache / ("0" * 31)).mkdir()
    (cache / ("a" * 32)).mkdir()  # named like bucket's folders (an md5, say), but not bucket's
    (cache / ("a" * 32) / "theirs.txt").write_text("not bucket's either")
    result = script.run({"cacheclear": "1", "g_cache": str(cache)})
    assert result == {"rc": 0, "summary": f"bucket: cleared the cache in {cache} (2 files, 10 B)", "lines": []}
    assert sorted(p.name for p in cache.iterdir()) == ["0" * 31, "a" * 32, "notes.txt", "project"]
    assert (cache / ("a" * 32) / "theirs.txt").exists()
    result = script.run({"cacheclear": "1", "g_cache": str(tmp_path / "none")})
    assert result["summary"] == f"bucket: cleared the cache in {tmp_path / 'none'} (0 files, 0 B)"


def test_result_file_says_whether_the_file_came_from_the_cache(tmp_path):
    script.write_result(str(tmp_path / "res.do"), {"rc": 0, "cached": 1, "dest": "/c/x.dta"})
    text = (tmp_path / "res.do").read_text()
    assert 'local s3cached : display "1"' in text and 'local s3dest : display "/c/x.dta"' in text


# ---- mintd's settings when nothing was chosen -------------------------------------------


def _mintd(aws_home, endpoint, keys=True):
    (aws_home / "mintd").mkdir(exist_ok=True)
    (aws_home / "mintd" / "config.yaml").write_text(f"registry_url: https://example.org/registry\nstorage_endpoint: {endpoint}\n")
    if keys:
        with open(aws_home / "credentials", "a") as f:
            f.write("[mintd]\naws_access_key_id = testing\naws_secret_access_key = testing\n")


def _mintd_defaults(request=None):
    return tuple(setting.value for setting in script.Config(request or {}).mintd())


def _settings(endpoint="", profile=""):
    return tuple(setting.value for setting in script.Config({"endpoint": endpoint, "profile": profile}).endpoint_profile())


def test_mintd_defaults_follow_mintd(aws_home, monkeypatch):
    assert _mintd_defaults() == ("", "")  # no mintd config
    _mintd(aws_home, "https://s3.example.org", keys=False)
    assert _mintd_defaults() == ("https://s3.example.org", "")  # mintd without a [mintd] profile
    _mintd(aws_home, "https://s3.example.org")
    assert _mintd_defaults() == ("https://s3.example.org", "mintd")
    monkeypatch.setenv("AWS_SHARED_CREDENTIALS_FILE", "")  # set but empty: no credentials file
    assert _mintd_defaults() == ("https://s3.example.org", "")


def test_a_broken_mintd_config_is_one_line(aws_home):
    (aws_home / "mintd").mkdir()
    (aws_home / "mintd" / "config.yaml").write_text("storage_endpoint: [unclosed\n")
    with pytest.raises(BucketError) as info:
        _mintd_defaults()
    assert info.value.rc == 198 and "cannot read mintd's config" in str(info.value)


@pytest.mark.parametrize(
    "endpoint, profile, environ, expected",
    [
        ("", "", {}, ("https://s3.example.org", "mintd")),                 # nothing chosen: mintd's
        ("https://other.example", "", {}, ("https://other.example", "")),  # never lab keys to a typed endpoint
        ("", "mine", {}, ("", "mine")),
        ("", "", {"AWS_PROFILE": "mine"}, ("", "")),
        ("", "", {"AWS_DEFAULT_PROFILE": "mine"}, ("", "")),
        ("", "", {"AWS_ACCESS_KEY_ID": "AKIA"}, ("", "")),
        ("", "", {"AWS_ENDPOINT_URL": "https://other.example"}, ("", "")),
    ],
)
def test_mintd_settings_only_when_nothing_was_chosen(aws_home, monkeypatch, endpoint, profile, environ, expected):
    _mintd(aws_home, "https://s3.example.org")
    for var, value in environ.items():
        monkeypatch.setenv(var, value)
    assert _settings(endpoint, profile) == expected


def test_run_with_no_options_reads_through_mintd(s3, bucket, endpoint, aws_home, tmp_path):
    s3.put_object(Bucket=bucket, Key="x.csv", Body=b"a\n1\n")
    _mintd(aws_home, endpoint)
    result = script.run(_request(tmp_path, "", url="s3://vers/x.csv"))
    assert result["rc"] == 0 and result["size"] == 4


# ---- failures: one line, a Stata return code -----------------------------------------


def test_unknown_profile_is_672_and_names_the_files_in_use(endpoint, aws_home):
    # AWS_CONFIG_FILE and AWS_SHARED_CREDENTIALS_FILE point at the test's files, not ~/.aws
    assert _fails(672, "s3://b/x.dta", endpoint=endpoint, profile="nosuch") == \
        f"AWS profile nosuch not found in {aws_home / 'config'} or {aws_home / 'credentials'}"


def test_without_the_environment_the_message_names_the_usual_files(monkeypatch):
    monkeypatch.delenv("AWS_CONFIG_FILE", raising=False)
    monkeypatch.delenv("AWS_SHARED_CREDENTIALS_FILE", raising=False)
    assert script._aws_files() == ("~/.aws/config", "~/.aws/credentials")


def test_no_credentials_is_672(endpoint, aws_home):
    (aws_home / "config").write_text("[profile nokeys]\nregion = us-east-1\n")
    msg = _fails(672, "s3://b/x.dta", endpoint=endpoint, profile="nokeys")
    assert msg.startswith("no AWS credentials") and msg.endswith(f"add one to {aws_home / 'credentials'}")


def test_unreachable_endpoint_is_677_and_quick(endpoint):
    start = time.monotonic()
    assert "could not reach http://127.0.0.1:1" in _fails(677, "s3://b/x.dta", endpoint="http://127.0.0.1:1")
    assert time.monotonic() - start < 30


def test_endpoint_that_is_not_a_url_is_198(endpoint):
    _fails(198, "s3://b/x.dta", endpoint="s3.wasabisys.com")


def test_bad_credentials_are_672(s3, bucket, endpoint, enable_auth, aws_home):
    s3.put_object(Bucket=bucket, Key="x.dta", Body=b"x")
    enable_auth()
    msg = _fails(672, "s3://vers/x.dta", endpoint=endpoint)
    assert msg.startswith("access denied to s3://vers/x.dta")
    # A listing has a response body, so S3 says which credentials problem it was
    msg = _fails(672, "s3://vers/", endpoint=endpoint)
    assert "InvalidAccessKeyId" in msg


def test_access_denied_is_672(s3, bucket, endpoint, enable_auth, aws_home):
    s3.put_object(Bucket=bucket, Key="x.dta", Body=b"x")
    iam = boto3.client("iam", endpoint_url=endpoint, region_name="us-east-1")
    iam.create_user(UserName="nobody")
    key = iam.create_access_key(UserName="nobody")["AccessKey"]
    (aws_home / "credentials").write_text(
        f"[nobody]\naws_access_key_id = {key['AccessKeyId']}\naws_secret_access_key = {key['SecretAccessKey']}\n"
    )
    enable_auth()
    msg = _fails(672, "s3://vers/x.dta", endpoint=endpoint, profile="nobody")
    assert msg.startswith("access denied to s3://vers/x.dta with profile nobody")


# ---- the endpoint can come from the profile (design check) --------------------------


def test_endpoint_url_in_a_config_profile_is_used(s3, bucket, endpoint, aws_home):
    s3.put_object(Bucket=bucket, Key="x.dta", Body=b"abc")
    (aws_home / "config").write_text(f"[profile lab]\nregion = us-east-1\nendpoint_url = {endpoint}\n")
    (aws_home / "credentials").write_text("[lab]\naws_access_key_id = testing\naws_secret_access_key = testing\n")
    [obj], _ = find("s3://vers/x.dta", profile="lab")
    assert obj.size == 3


# ---- 64-bit integers, and the memory the data take ----------------------------------------

def _types(path):
    return dict(duckdb.execute("SELECT column_name, column_type FROM (DESCRIBE SELECT * FROM read_parquet(?))",
                               [str(path)]).fetchall())


def test_finalize_converts_64_bit_integers_that_a_long_cannot_hold(tmp_path):
    raw = tmp_path / "raw.parquet"
    duckdb.execute(f"COPY ({WIDE}) TO '{raw}' (FORMAT parquet)")
    ready = script.finalize(str(raw), str(tmp_path / "fixed.parquet"), "s3://b/x.parquet")
    assert ready.path == str(tmp_path / "fixed.parquet") and (ready.rows, ready.columns, ready.emptyrow) == (3, 6, False)
    assert _types(ready.path) == {"id": "INTEGER", "fits": "BIGINT", "mid": "DOUBLE", "big": "VARCHAR",
                                  "ubig": "VARCHAR", "s": "VARCHAR"}
    assert _rows(ready.path)[1] == (2, 2147483620, 3000000000.0, "9007199254740993", "18446744073709551615", "bb")
    assert ready.notes == ["(bucket converted 64-bit integer columns that a Stata long cannot hold: "
                           "mid to double, big to text, ubig to text)"]
    # long 4, long 4, double 8, 16 and 20 digits, str2: 54 bytes a row
    assert ready.memory == 3 * 54


def test_finalize_leaves_a_file_stata_can_read_as_it_is(tmp_path):
    raw = tmp_path / "raw.parquet"
    duckdb.execute(f"COPY (SELECT 1::BIGINT AS a, 'xyz' AS s, repeat('y', 3000) AS long) TO '{raw}' (FORMAT parquet)")
    ready = script.finalize(str(raw), str(tmp_path / "fixed.parquet"), "s3://b/x.parquet")
    assert ready.path == str(raw) and ready.notes == [] and not (tmp_path / "fixed.parquet").exists()
    assert ready.memory == 4 + 3 + (8 + 3000)  # a long, a str3 and a strL


def test_64_bit_integers_convert_in_whole_and_partial_reads(s3, bucket, endpoint, tmp_path):
    s3.put_object(Bucket=bucket, Key="w.parquet", Body=_parquet(tmp_path, WIDE))
    whole = script.run(_request(tmp_path, endpoint, url="s3://vers/w.parquet"))
    part = script.run(_request(tmp_path, endpoint, url="s3://vers/w.parquet", usingform="1", vars="id mid", where="id > 1"))
    assert whole["lines"] == ["(bucket converted 64-bit integer columns that a Stata long cannot hold: "
                              "mid to double, big to text, ubig to text)"]
    assert part["lines"] == ["(bucket converted 64-bit integer columns that a Stata long cannot hold: mid to double)"]
    for result in whole, part:
        assert result["dest"].startswith(str(tmp_path / "run" / "_stata")) and result["path"] == result["dest"]
    assert _rows(part["dest"]) == [(2, 3000000000.0), (3, -9007199254740992.0)]
    assert whole["loading"] == "(loading 3 rows of 6 columns, about 162 B in Stata)" and whole["rows"] == 3
    assert part["loading"] == "(loading 2 rows of 2 columns, about 24 B in Stata)"


def _dta_header(release, k, n):
    order = "<"
    k_bytes = struct.pack(order + ("I" if release >= 119 else "H"), k)
    n_bytes = struct.pack(order + ("Q" if release >= 118 else "I"), n)
    return (f"<stata_dta><header><release>{release}</release><byteorder>LSF</byteorder><K>".encode()
            + k_bytes + b"</K><N>" + n_bytes + b"</N><label>" + b"x" * 100)


@pytest.mark.parametrize("release", [117, 118, 119])
def test_dta_shape_reads_the_header(tmp_path, release):
    (tmp_path / "x.dta").write_bytes(_dta_header(release, 12, 74))
    assert script.dta_shape(str(tmp_path / "x.dta")) == (74, 12)


def test_dta_shape_of_an_old_or_unknown_file(tmp_path):
    (tmp_path / "old.dta").write_bytes(bytes([114, 1, 1, 0]) + struct.pack(">HI", 12, 74) + b"x" * 100)
    (tmp_path / "junk.dta").write_bytes(b"not a dta")
    assert script.dta_shape(str(tmp_path / "old.dta")) == (74, 12)
    assert script.dta_shape(str(tmp_path / "junk.dta")) is None and script.dta_shape(str(tmp_path / "none.dta")) is None


def test_a_dta_read_says_what_it_is_about_to_load(s3, bucket, endpoint, tmp_path):
    body = _dta_header(118, 12, 74)
    s3.put_object(Bucket=bucket, Key="x.dta", Body=body)
    whole = script.run(_request(tmp_path, endpoint, url="s3://vers/x.dta"))
    assert whole["loading"] == f"(loading 74 rows of 12 columns, about {len(body)} B in Stata)"
    part = script.run(_request(tmp_path, endpoint, url="s3://vers/x.dta", usingform="1", vars="make"))
    assert part["loading"] == f"(loading 74 rows of some of 12 columns, at most {len(body)} B in Stata)"


# ---- several Parquet files read as one ------------------------------------------------------

def _core(s3, bucket, tmp_path, readme=True):
    versions = {key: s3.put_object(Bucket=bucket, Key=key, Body=_parquet(tmp_path, sql))["VersionId"]
                for key, sql in CORE.items()}
    if readme:
        s3.put_object(Bucket=bucket, Key="core/readme.txt", Body=b"not data")
    return versions


def test_a_varlist_or_where_reads_every_parquet_file_in_a_folder_as_one(s3, bucket, endpoint, tmp_path, object_gets):
    _core(s3, bucket, tmp_path)
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/core/", usingform="1", vars="id entity",
                                 where="state = 'CT'"))
    assert result["rc"] == 0 and result["nfiles"] == 3 and result["url"] == "s3://vers/core/" and result["version"] == ""
    assert _columns(result["dest"]) == ["id", "entity", "_source"]
    assert sorted(_rows(result["dest"])) == [("1003", "1.0", "core/core_2007.parquet"),
                                             ("1005", "1", "core/core_2020.parquet"),
                                             ("1007", "1", "core/core_2021.parquet")]
    assert result["lines"] == [
        "(left out 1 file that is not .dta, .parquet or .csv: readme.txt)",
        "column id is BIGINT in 2 files and VARCHAR in 1 file (core_2007.parquet): read as VARCHAR (a string in Stata)",
        "column entity is VARCHAR in 2 files and DOUBLE in 1 file (core_2007.parquet): read as VARCHAR (a string in Stata)",
    ]
    assert result["fetched"] == sum(get["bytes"] for get in object_gets) > 0
    size = sum(s3.head_object(Bucket=bucket, Key=key)["ContentLength"] for key in CORE)
    assert result["size"] == size
    assert result["summary"] == (f"bucket: s3://vers/core/ (3 Parquet files, {script.human_size(size)}, "
                                 f"fetched {script.human_size(result['fetched'])}, 2 of 4 columns)")


def test_a_folder_read_says_which_files_lack_a_column(s3, bucket, endpoint, tmp_path):
    _core(s3, bucket, tmp_path, readme=False)
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/core", usingform="1", vars="id",
                                 where="startdate IS NULL"))
    assert "column startdate is not in 2 files (core_2020.parquet, core_2021.parquet): missing for their rows" in result["lines"]
    assert sorted(row[0] for row in _rows(result["dest"])) == ["1005", "1006", "1007"]


def test_a_folder_read_pins_each_file_to_the_version_its_lookup_saw(s3, bucket, endpoint, tmp_path, object_gets,
                                                                    monkeypatch):
    versions = _core(s3, bucket, tmp_path)
    real_head_all = script.head_all

    def overwritten_after_the_lookup(client, entries):
        objs = real_head_all(client, entries)
        s3.put_object(Bucket=bucket, Key="core/core_2020.parquet",
                      Body=_parquet(tmp_path, "SELECT 9999::BIGINT AS id, '9' AS entity, 'CT' AS state"))
        return objs

    monkeypatch.setattr(script, "head_all", overwritten_after_the_lookup)
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/core/", where="state = 'CT'"))
    assert "9999" not in [row[0] for row in _rows(result["dest"])]
    assert {(get["key"], get["query"]["versionId"][0]) for get in object_gets} == set(versions.items())


def test_a_folder_read_of_whole_files_with_allfiles(s3, bucket, endpoint, tmp_path, s3_calls):
    _core(s3, bucket, tmp_path)
    size = sum(s3.head_object(Bucket=bucket, Key=key)["ContentLength"] for key in CORE)
    request = _request(tmp_path, endpoint, url="s3://vers/core/", allfiles="1", cache="1")
    first = script.run(request)
    assert (first["nfiles"], first["cached"], first["fetched"], first["size"]) == (3, 0, size, size)
    assert _columns(first["dest"]) == ["id", "entity", "startdate", "state", "_source"] and len(_rows(first["dest"])) == 5
    assert first["summary"] == f"bucket: s3://vers/core/ (3 Parquet files, {script.human_size(size)}, fetched {script.human_size(size)})"
    # each file went into the cache, whole, so the next read sends for none of them
    s3_calls.clear()
    second = script.run(request)
    assert (second["cached"], second["fetched"]) == (1, 0) and not [call for call in s3_calls if call[0] == "GET" and "core_" in call[1]]
    assert second["summary"].endswith(", from the cache)")


def test_a_folder_without_allfiles_or_a_varlist_is_listed_with_its_size(s3, bucket, endpoint, tmp_path):
    _core(s3, bucket, tmp_path)
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/core/", opts="clear"))
    size = sum(s3.head_object(Bucket=bucket, Key=f"core/{name}")["ContentLength"]
               for name in ["core_2007.parquet", "core_2020.parquet", "core_2021.parquet", "readme.txt"])
    assert result["rc"] == 198 and result["msg"] == ("s3://vers/core/ holds 4 files: click one above, or give the path to "
                                                     "one; a varlist, where() (Parquet only) or allfiles reads all its .dta, "
                                                     ".parquet and .csv files as one dataset")
    largest = max(CORE, key=lambda key: s3.head_object(Bucket=bucket, Key=key)["ContentLength"])
    assert result["lines"][-2:] == [
        f"  (4 files, {script.human_size(size)} in all)",
        f'  To read part of the largest: {{cmd:bucket}} {{it:varlist}} {{cmd:using "s3://vers/{largest}", '
        'where("}{it:condition}{cmd:") clear}']


def test_listing_footer_when_the_listing_is_cut_short():
    files = [S3Object("b", "d/a.dta", 1500), S3Object("b", "d/c.csv", 10)]
    assert script.listing_footer(files, True, "") == ["  (2 files, 1.5 KB in those listed)"]


def test_a_folder_read_leaves_out_a_file_with_no_columns(s3, bucket, endpoint, tmp_path):
    _core(s3, bucket, tmp_path, readme=False)
    s3.put_object(Bucket=bucket, Key="core/empty.parquet", Body=NO_COLUMNS)
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/core/", allfiles="1"))
    assert result["nfiles"] == 4 and len(_rows(result["dest"])) == 5
    assert result["lines"][0] == "(left out 1 file with no columns: empty.parquet)"
    # one that is not Parquet at all is an error that names it
    s3.put_object(Bucket=bucket, Key="core/bad.parquet", Body=b"not parquet")
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, endpoint, url="s3://vers/core/", where="state = 'CT'"))
    assert info.value.rc == 610 and str(info.value).startswith("s3://vers/core/bad.parquet is not a Parquet file that can be read")


def test_a_column_named_source_already_is_110(s3, bucket, endpoint, tmp_path):
    for key in ["d/a.parquet", "d/b.parquet"]:
        s3.put_object(Bucket=bucket, Key=key, Body=_parquet(tmp_path, "SELECT 1 AS x, 'f' AS _source"))
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, endpoint, url="s3://vers/d/", where="x = 1"))
    assert info.value.rc == 110 and "have a column _source already" in str(info.value)


def test_md5_with_a_folder_is_198(s3, bucket, endpoint, tmp_path):
    _core(s3, bucket, tmp_path)
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, endpoint, url="s3://vers/core/", where="state = 'CT'", md5="0" * 32))
    assert info.value.rc == 198 and "give each file's md5 in a manifest()" in str(info.value)


# ---- manifest(): a list of files, each pinned ----------------------------------------------


def _manifest(tmp_path, lines, name="files.txt"):
    path = tmp_path / name
    path.write_bytes(("\n".join(lines) + "\n").encode("utf-8"))
    return str(path)


def test_read_manifest(tmp_path):
    md5 = "A" * 32
    path = _manifest(tmp_path, ["# the files of a release", "", f"s3://b/d/a.parquet\tv1\t{md5}", "s3://b/d/b c.parquet",
                                "s3://b/d/c.parquet\t\t", "s3://b/d/d.parquet\tv4\r", "  # indented comment"])
    assert script.read_manifest(path) == [
        script.Entry("b", "d/a.parquet", "v1", "a" * 32), script.Entry("b", "d/b c.parquet"),
        script.Entry("b", "d/c.parquet"), script.Entry("b", "d/d.parquet", "v4")]


@pytest.mark.parametrize("lines, rc, text", [
    (["s3://b/d/"], 198, "line 1 names a folder, s3://b/d/: list each file"),
    (["# only a comment"], 198, "lists no files"),
    (["s3://b/a.parquet\tv\tmd5\textra"], 198, "line 1 has 4 tab-separated fields"),
    (["s3://b/a.parquet\tv1\tnot-an-md5"], 198, "line 1: md5(not-an-md5) is not an md5"),
    (["", "b/a.parquet"], 198, 'line 2: "b/a.parquet" is not an S3 path'),
])
def test_read_manifest_rejects(tmp_path, lines, rc, text):
    with pytest.raises(BucketError) as info:
        script.read_manifest(_manifest(tmp_path, lines))
    assert info.value.rc == rc and text in str(info.value)


def test_a_manifest_that_is_not_there_is_601(tmp_path):
    with pytest.raises(BucketError) as info:
        script.read_manifest(str(tmp_path / "none.txt"))
    assert info.value.rc == 601 and str(info.value) == f"manifest({tmp_path / 'none.txt'}) not found"


def test_a_manifest_reads_each_file_at_its_version(s3, bucket, endpoint, tmp_path, object_gets):
    versions = _core(s3, bucket, tmp_path, readme=False)
    s3.put_object(Bucket=bucket, Key="core/core_2020.parquet",
                  Body=_parquet(tmp_path, "SELECT 9999::BIGINT AS id, '9' AS entity, 'CT' AS state"))
    path = _manifest(tmp_path, [f"s3://vers/{key}\t{version}" for key, version in versions.items()])
    result = script.run(_request(tmp_path, endpoint, manifest=path, where="state = 'CT'"))
    assert result["url"] == "" and result["nfiles"] == 3
    assert sorted(row[0] for row in _rows(result["dest"])) == ["1003", "1005", "1007"]  # 2020 as the manifest pins it
    assert {(get["key"], get["query"]["versionId"][0]) for get in object_gets} == set(versions.items())
    assert result["summary"].startswith(f"bucket: manifest({path}) (3 Parquet files, ")


def test_a_manifest_read_whole_checks_each_md5(s3, bucket, endpoint, tmp_path):
    _core(s3, bucket, tmp_path, readme=False)
    md5s = {key: s3.head_object(Bucket=bucket, Key=key)["ETag"].strip('"') for key in CORE}
    good = _manifest(tmp_path, [f"s3://vers/{key}\t\t{md5}" for key, md5 in md5s.items()], "good.txt")
    assert len(_rows(script.run(_request(tmp_path, endpoint, manifest=good))["dest"])) == 5
    bad = _manifest(tmp_path, [f"s3://vers/{key}\t\t{'0' * 32 if '2020' in key else md5}" for key, md5 in md5s.items()],
                    "bad.txt")
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, endpoint, manifest=bad, cache="1"))
    assert info.value.rc == 639 and "core_2020.parquet" in str(info.value)
    assert not [p for p in _cache_files(tmp_path) if "core_2020" in p.name]


def test_a_manifest_of_versions_read_from_the_cache_needs_no_s3(s3, bucket, endpoint, tmp_path, s3_calls):
    versions = _core(s3, bucket, tmp_path, readme=False)
    path = _manifest(tmp_path, [f"s3://vers/{key}\t{version}" for key, version in versions.items()])
    for fields in ({}, {"usingform": "0", "vars": "id", "where": "state = 'CT'"}):
        first = script.run(_request(tmp_path, endpoint, manifest=path, cache="1", **fields))
        assert first["cached"] == 0
        s3_calls.clear()
        again = script.run(_request(tmp_path, endpoint, manifest=path, cache="1", profile="nosuch", **fields))
        assert s3_calls == [] and again["cached"] == 1 and again["fetched"] == 0 and again["size"] == first["size"]
        assert sorted(_rows(again["dest"])) == sorted(_rows(first["dest"]))
        # a different endpoint misses the cache
        with pytest.raises(BucketError) as info:
            script.run(_request(tmp_path, "http://127.0.0.1:1", manifest=path, cache="1", **fields))
        assert info.value.rc == 677


@pytest.mark.parametrize("fields, text", [
    ({"version": "v1"}, "give each file's S3 version and md5 in the manifest"),
    ({"md5": "0" * 32}, "give each file's S3 version and md5 in the manifest"),
])
def test_a_manifest_with_version_or_md5_is_198(tmp_path, fields, text):
    path = _manifest(tmp_path, ["s3://b/a.parquet"])
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, "", manifest=path, **fields))
    assert info.value.rc == 198 and text in str(info.value)


def test_a_manifest_lists_only_dta_parquet_and_csv_files(tmp_path):
    path = _manifest(tmp_path, ["s3://b/a.parquet", "s3://b/b.csv", "s3://b/c.txt"])
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, "", manifest=path))
    assert info.value.rc == 198 and "s3://b/c.txt, which is not a .dta, .parquet or .csv file" in str(info.value)


# ---- the cache, for part of a file --------------------------------------------------------


def test_part_of_a_file_is_cached_by_version_varlist_and_where(s3, bucket, endpoint, tmp_path, s3_calls):
    put = s3.put_object(Bucket=bucket, Key="x.parquet", Body=_parquet(tmp_path, SMALL))
    request = _request(tmp_path, endpoint, url="s3://vers/x.parquet", cache="1", usingform="1", vars="s x",
                       where='"x > 1"')
    first = script.run(request)
    assert first["cached"] == 0 and first["path"].startswith(str(tmp_path / "cache")) and first["fetched"] > 0
    # the latest version, cached: S3 is asked which version that is, and sends nothing
    s3_calls.clear()
    second = script.run(request)
    assert s3_calls == [("HEAD", "/vers/x.parquet")]
    assert (second["cached"], second["fetched"], second["path"], second["size"]) == (1, 0, first["path"], first["size"])
    assert _rows(second["dest"]) == [("b", 2), ("c", 3)]
    assert second["summary"] == (f"bucket: s3://vers/x.parquet ({script.human_size(first['size'])} file, 2 of 3 columns, "
                                 f"S3 version {put['VersionId']}, from the cache)")
    # with version(), no request at all (unknown profile would fail if S3 were called)
    s3_calls.clear()
    assert script.run(dict(request, version=put["VersionId"], profile="nosuch"))["cached"] == 1
    assert s3_calls == []
    # a different endpoint misses the cache
    with pytest.raises(BucketError) as info:
        script.run(dict(request, version=put["VersionId"], endpoint="http://127.0.0.1:1"))
    assert info.value.rc == 677
    # the same varlist and where(), typed another way, are the same; others are not
    assert script.run(dict(request, vars=" s  x s ", where="x > 1"))["cached"] == 1
    assert script.run(dict(request, vars="x s"))["cached"] == 0
    assert script.run(dict(request, where="x > 2"))["cached"] == 0
    assert script.clear_cache(str(tmp_path / "cache"))[0] == 3  # three parts; not the markers or sidecars


def test_part_of_a_file_without_a_version_is_not_cached(s3, endpoint, tmp_path):
    s3.create_bucket(Bucket="plain")
    s3.put_object(Bucket="plain", Key="x.parquet", Body=_parquet(tmp_path, SMALL))
    result = script.run(_request(tmp_path, endpoint, url="s3://plain/x.parquet", cache="1", where="x > 1"))
    assert result["cached"] == 0 and _cache_files(tmp_path) == []


def test_no_matching_rows_from_the_cache_still_load_as_an_empty_dataset(s3, bucket, endpoint, tmp_path):
    s3.put_object(Bucket=bucket, Key="x.parquet", Body=_parquet(tmp_path, SMALL))
    request = _request(tmp_path, endpoint, url="s3://vers/x.parquet", cache="1", where="x > 100")
    for cached in (0, 1):
        result = script.run(request)
        assert (result["cached"], result["emptyrow"], result["rows"]) == (cached, 1, 0)
        assert _rows(result["dest"]) == [(None, None, None)]


# ---- describe ------------------------------------------------------------------------------


def test_describe_reads_only_the_footer(s3, bucket, endpoint, tmp_path, object_gets):
    s3.put_object(Bucket=bucket, Key="big.parquet", Body=_parquet(tmp_path, BIG, row_group_size=10_000))
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/big.parquet", usingform="1", describe="1"))
    assert (result["describe"], result["nobs"], result["k"], result["varlist"]) == (1, 100_000, 4, "id state zip note")
    size = result["size"]
    assert result["fetched"] == sum(get["bytes"] for get in object_gets) < size / 20
    assert all(get["range"].endswith(f"-{size - 1}") for get in object_gets)  # only the end of the file
    assert result["lines"][0] == "  100,000 rows, 4 columns, 10 row groups"
    assert [line.split() for line in result["lines"][2:]] == [
        ["column", "type", "in", "file", "in", "Stata"], ["id", "BIGINT", "long"], ["state", "VARCHAR", "str"],
        ["zip", "VARCHAR", "str"], ["note", "VARCHAR", "str"]]
    assert result["summary"].startswith("bucket: s3://vers/big.parquet (4.6 MB, S3 version ")
    assert not (tmp_path / "run").exists()


def test_describe_says_how_64_bit_integers_load(s3, bucket, endpoint, tmp_path):
    s3.put_object(Bucket=bucket, Key="w.parquet", Body=_parquet(tmp_path, WIDE))
    lines = script.run(_request(tmp_path, endpoint, url="s3://vers/w.parquet", describe="1"))["lines"]
    assert [line.split()[-1] for line in lines[3:]] == ["long", "long", "double", "str", "str", "str"]


def test_describe_a_folder_lists_its_files_to_describe(s3, bucket, endpoint, tmp_path):
    _core(s3, bucket, tmp_path, readme=False)
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/core/", describe="1", opts="endpoint(x)"))
    assert result["rc"] == 198 and result["msg"].endswith("click one above to describe it, or give the path to one")
    assert result["lines"][0].startswith('  {stata `"bucket describe using "s3://vers/core/core_2007.parquet", endpoint(x)"\'')
    assert len(result["lines"]) == 4  # three files and their size: no example of reading part of one


@pytest.mark.parametrize("key, fields, text", [
    ("x.csv", {}, "is not a .parquet file"),
    ("x.parquet", {"where": "x > 1"}, "bucket describe takes the path of one file"),
])
def test_describe_refuses(s3, bucket, endpoint, tmp_path, key, fields, text):
    s3.put_object(Bucket=bucket, Key=key, Body=b"x")
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, endpoint, url=f"s3://vers/{key}", describe="1", **fields))
    assert info.value.rc == 198 and text in str(info.value)


# ---- where() and varlist errors ------------------------------------------------------------

TINY = "SELECT 1 AS id, 'CT' AS state, DATE '2020-01-01' AS d"


@pytest.mark.parametrize("where, rc, text, hint", [
    ('state == "CT"', 111, 'where(): Binder Error: Referenced column "CT" not found in FROM clause! Candidate bindings: ',
     "hint: in SQL, text goes in single quotes, as in 'CT'; double quotes name a column"),
    ("state = CT", 111, 'Referenced column "CT" not found', "hint: if CT is text, not a column, put it in single quotes: 'CT'"),
    ("stat = 'CT'", 111, 'Referenced column "stat" not found in FROM clause! Candidate bindings: "state"', None),
    ("inlist(state, 'CT', 'NY')", 198, "Scalar Function with name inlist does not exist! Did you mean",
     "hint: SQL has no inlist(): for Stata's inlist(x, \"a\", \"b\"), write x IN ('a', 'b')"),
    ("d >= td(01jan2007)", 198, 'where(): Parser Error: syntax error at or near "jan2007"',
     "hint: write a date as DATE 'YYYY-MM-DD', as in d >= DATE '2007-01-01', not td(01jan2007)"),
])
def test_where_errors_keep_duckdbs_suggestion_and_add_hints(s3, bucket, endpoint, tmp_path, where, rc, text, hint):
    s3.put_object(Bucket=bucket, Key="t.parquet", Body=_parquet(tmp_path, TINY))
    [obj], _ = find("s3://vers/t.parquet", endpoint=endpoint)
    with pytest.raises(BucketError) as info:
        subset(obj, str(tmp_path / "out.parquet"), [], where, endpoint=endpoint)
    assert info.value.rc == rc and text in str(info.value) and "LINE 1" not in str(info.value)
    assert info.value.lines == ([hint] if hint else [])


COLUMNS = ["id", "group1", "group2", "addrstatename", "addrzip", "addrphone", "zip-code"]


@pytest.mark.parametrize("tokens, names", [
    (["id", "group*"], ["id", "group1", "group2"]),
    (["addrstatename-addrzip"], ["addrstatename", "addrzip"]),
    (["a?drz*", "id", "id", "addr*"], ["addrzip", "id", "addrstatename", "addrphone"]),
    (["zip-code"], ["zip-code"]),  # a column whose name holds a hyphen
])
def test_expand_varlist(tokens, names):
    assert script.expand_varlist(tokens, COLUMNS, "s3://b/x.parquet") == names


@pytest.mark.parametrize("tokens, rc, message", [
    (["addrstate"], 111, "variable addrstate not found in s3://b/x.parquet; close names: addrstatename"),
    (["ID"], 111, "variable ID not found in s3://b/x.parquet; close names: id"),
    (["qqq"], 111, "variable qqq not found in s3://b/x.parquet"),
    (["nope*"], 111, "variable nope* not found in s3://b/x.parquet: no column matches it"),
    (["id-nope"], 111, "variable nope not found in s3://b/x.parquet"),
    (["addrzip-addrstatename"], 198, "addrzip-addrstatename: addrzip comes after addrstatename in s3://b/x.parquet"),
])
def test_expand_varlist_errors_name_close_columns(tokens, rc, message):
    with pytest.raises(BucketError) as info:
        script.expand_varlist(tokens, COLUMNS, "s3://b/x.parquet")
    assert info.value.rc == rc and str(info.value) == message


def test_a_varlist_with_a_wildcard_reads_those_columns(s3, bucket, endpoint, tmp_path):
    s3.put_object(Bucket=bucket, Key="x.parquet", Body=_parquet(tmp_path, SMALL))
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/x.parquet", usingform="1", vars="s-v x*"))
    assert _columns(result["dest"]) == ["s", "v", "x"]


# ---- the request file ----------------------------------------------------------------------


def test_request_values_keep_every_character_but_a_line_feed(tmp_path):
    # str.splitlines() would also end a line at each of these
    value = "s3://b/a b\x85c\rd\x1ce\x1df\x1eg\x0bh\x0ci.parquet"
    (tmp_path / "req.txt").write_bytes(f"url={value}\nwhere=x = 'a=b'\n".encode("utf-8"))
    assert script.read_request(str(tmp_path / "req.txt")) == {"url": value, "where": "x = 'a=b'"}


# ---- the config file and the settings ------------------------------------------------------


def test_read_config(bucket_settings):
    bucket_settings.write_text(
        "# bucket's settings\n\n"
        "endpoint: https://s3.example.org   # a comment\n"
        'profile: "lab keys"\n'
        "cache: '~/my cache' # quoted\n"
        "region:\tus-east-2\r\n"
        "uv_dirs: /a/bin:/b # c\n"
        "uv: C:\\Users\\me\\uv.exe\n")
    values, warnings = script.read_config(str(bucket_settings))
    assert values == {"endpoint": "https://s3.example.org", "profile": "lab keys",
                      "cache": os.path.expanduser("~/my cache"), "region": "us-east-2", "uv_dirs": "/a/bin:/b",
                      "uv": "C:\\Users\\me\\uv.exe"}
    assert warnings == []
    assert script.read_config(str(bucket_settings.parent / "none.yaml")) == ({}, [])  # no file: no settings


def test_a_key_bucket_does_not_know_is_a_warning(bucket_settings, tmp_path):
    bucket_settings.write_text("cache_folder: /x\nregion: us-east-2\n")
    values, [warning] = script.read_config(str(bucket_settings))
    assert values == {"region": "us-east-2"}
    assert warning.startswith(f"(bucket: the config file {bucket_settings} sets cache_folder, which bucket does not know; "
                              "it is ignored. The keys are endpoint, profile, region,")
    # a run shows it, above what it prints
    result = script.run({"cacheclear": "1", "g_cache": str(tmp_path / "cache")})
    assert result["lines"] == [warning]


@pytest.mark.parametrize("text, message", [
    ("endpoint: s3.example.org\n", "endpoint in the config file {path} is s3.example.org, which is not a URL such as "
                                   "https://s3.wasabisys.com"),
    ("region: us east\n", "region in the config file {path} is us east, which is not an AWS region such as us-east-1"),
    ("mintd_profile: [mintd]\n", "mintd_profile in the config file {path} is [mintd], which is not the name of an AWS profile"),
    ("cache:\n", "cache in the config file {path} has no value: give one, or leave cache out"),
    ("cache: ''\n", "cache in the config file {path} has no value: give one, or leave cache out"),
    ("# x\nendpoint https://s3.example.org\n", "line 2 of the config file {path} is not a line key: value"),
    ("region:us-east-2\n", "line 1 of the config file {path} is not a line key: value"),
    ("  region: us-east-2\n", "line 1 of the config file {path} is not a line key: value"),
    ("cache: 'x\n", "line 1 of the config file {path} has a value whose quotes do not close it"),
    ("region: a\nregion: b\n", "the config file {path} sets region twice"),
])
def test_a_bad_config_file_is_198_naming_the_key_and_the_file(bucket_settings, tmp_path, text, message):
    bucket_settings.write_text(text)
    with pytest.raises(BucketError) as info:
        script.run({"cacheclear": "1", "g_cache": str(tmp_path / "cache")})
    assert info.value.rc == 198 and str(info.value) == message.format(path=bucket_settings)


def test_a_bad_global_or_environment_variable_names_itself(monkeypatch, tmp_path):
    with pytest.raises(BucketError) as info:
        script.Config({"g_endpoint": "s3.example.org"}).get("endpoint")
    assert str(info.value).startswith("endpoint in global BUCKET_ENDPOINT is s3.example.org, which is not a URL")
    monkeypatch.setenv("BUCKET_REGION", "us east")
    with pytest.raises(BucketError) as info:
        script.Config({}).get("region")
    assert str(info.value).startswith("region in environment variable BUCKET_REGION is us east, which is not")


def test_an_option_then_a_global_then_the_environment_then_the_config_file_then_the_default(bucket_settings, monkeypatch):
    def region(**request):
        setting = script.Config(request).get("region")
        return setting.value, setting.source

    assert region() == ("", "default")
    bucket_settings.write_text("region: eu-west-1\n")
    assert region() == ("eu-west-1", "config file")
    monkeypatch.setenv("BUCKET_REGION", "us-west-2")
    assert region() == ("us-west-2", "environment variable BUCKET_REGION")
    assert region(g_region="ap-south-1") == ("ap-south-1", "global BUCKET_REGION")
    assert region(g_region="ap-south-1", region="ca-central-1") == ("ca-central-1", "option")


def test_the_config_file_moves_the_cache(s3, bucket, endpoint, tmp_path, bucket_settings):
    bucket_settings.write_text(f"cache: {tmp_path / 'elsewhere'}\n")
    s3.put_object(Bucket=bucket, Key="x.dta", Body=b"12345")
    request = _request(tmp_path, endpoint, url="s3://vers/x.dta", cache="1")
    del request["g_cache"]
    assert script.run(request)["dest"].startswith(str(tmp_path / "elsewhere"))
    assert script.run({"cacheclear": "1"})["summary"] == f"bucket: cleared the cache in {tmp_path / 'elsewhere'} (1 file, 5 B)"


def test_an_endpoint_or_profile_set_anywhere_turns_off_mintds(aws_home, bucket_settings, monkeypatch):
    _mintd(aws_home, "https://s3.example.org")
    assert _settings() == ("https://s3.example.org", "mintd")
    bucket_settings.write_text("endpoint: https://other.example\n")
    assert _settings() == ("https://other.example", "")  # never mintd's keys to another endpoint
    bucket_settings.write_text("profile: mine\n")
    assert _settings() == ("", "mine")
    assert _settings(endpoint="https://typed.example") == ("https://typed.example", "mine")
    bucket_settings.write_text("")
    monkeypatch.setenv("BUCKET_PROFILE", "fromenv")
    assert _settings() == ("", "fromenv")


def test_mintds_config_its_endpoint_key_and_profile_can_be_set(aws_home, bucket_settings, monkeypatch, tmp_path):
    monkeypatch.delenv("MINTD_CONFIG_DIR")
    (tmp_path / "lab").mkdir()
    (tmp_path / "lab" / "mintd.yaml").write_text("s3_endpoint: https://lab.example\n")
    with open(aws_home / "credentials", "a") as f:
        f.write("[lab]\naws_access_key_id = testing\naws_secret_access_key = testing\n")
    bucket_settings.write_text(f"mintd_config: {tmp_path / 'lab' / 'mintd.yaml'}\nmintd_endpoint_key: s3_endpoint\n"
                               "mintd_profile: lab\n")
    assert _mintd_defaults() == ("https://lab.example", "lab")
    # MINTD_CONFIG_DIR, an environment variable, comes before the config file
    _mintd(aws_home, "https://s3.example.org")
    monkeypatch.setenv("MINTD_CONFIG_DIR", str(aws_home / "mintd"))
    assert _mintd_defaults() == ("", "")  # mintd's own config has no s3_endpoint, so no profile either


def test_the_aws_files_can_be_set_in_the_config_file(s3, bucket, endpoint, aws_home, bucket_settings, monkeypatch,
                                                     tmp_path):
    s3.put_object(Bucket=bucket, Key="x.csv", Body=b"a\n1\n")
    (tmp_path / "other-credentials").write_text("[other]\naws_access_key_id = testing\naws_secret_access_key = testing\n")
    (tmp_path / "other-config").write_text(f"[profile other]\nregion = us-east-1\nendpoint_url = {endpoint}\n")
    monkeypatch.delenv("AWS_SHARED_CREDENTIALS_FILE")
    monkeypatch.delenv("AWS_CONFIG_FILE")
    bucket_settings.write_text(f"aws_config_file: {tmp_path / 'other-config'}\n"
                               f"aws_credentials_file: {tmp_path / 'other-credentials'}\nprofile: other\n")
    result = script.run(_request(tmp_path, "", url="s3://vers/x.csv"))
    assert result["rc"] == 0 and result["size"] == 4
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, "", url="s3://vers/x.csv", profile="nosuch"))
    assert str(info.value) == f"AWS profile nosuch not found in {tmp_path / 'other-config'} or {tmp_path / 'other-credentials'}"
    assert script.AWS_FILES == {}  # only while a run is under way


def test_settings_say_where_each_comes_from_and_show_no_secrets(aws_home, bucket_settings, monkeypatch, tmp_path):
    _mintd(aws_home, "https://s3.example.org")
    with open(aws_home / "credentials", "a") as f:
        f.write("[mine]\naws_access_key_id = AKIASHOWNOWHERE00000\naws_secret_access_key = SecretShownNowhere\n")
    bucket_settings.write_text(f"cache: {tmp_path / 'c'}\nregion: eu-west-1\n")
    monkeypatch.setenv("BUCKET_MINTD_PROFILE", "mine")
    result = script.run({"settings": "1", "uv": "/opt/bin/uv", "uvfrom": "PATH", "uvdirs": "~/.local/bin",
                         "uvdirsfrom": "default", "endpoint": "https://user:pw@s3.example.org/x?X-Amz-Signature=abc"})
    text = "\n".join(result["lines"])
    assert result["rc"] == 0 and result["settings"] == 1
    assert result["lines"][0] == f"config file: {bucket_settings} (environment variable BUCKET_CONFIG)"
    rows = {line.split()[0]: line.split(None, 1)[1] for line in result["lines"][3:]}
    assert list(rows) == list(script.KEYS)
    assert rows["endpoint"].split() == ["https://s3.example.org/x", "option"]
    assert rows["profile"].split()[:3] == ["(none:", "AWS's", "default"]  # not mintd's, as endpoint is set
    assert rows["profile"].endswith("default: not mintd's, as endpoint is set")
    assert rows["region"].split() == ["eu-west-1", "config", "file"]
    assert rows["cache"].split() == [str(tmp_path / "c"), "config", "file"]
    assert rows["mintd_profile"].split() == ["mine", "environment", "variable", "BUCKET_MINTD_PROFILE"]
    assert rows["mintd_config"].split() == [str(aws_home / "mintd" / "config.yaml"), "environment", "variable",
                                            "MINTD_CONFIG_DIR"]
    assert rows["uv"].split() == ["/opt/bin/uv", "PATH"]
    assert rows["aws_credentials_file"].split() == [str(aws_home / "credentials"), "environment", "variable",
                                                    "AWS_SHARED_CREDENTIALS_FILE"]
    for secret in ("AKIASHOWNOWHERE00000", "SecretShownNowhere", "testing", "pw", "X-Amz-Signature"):
        assert secret not in text
    # with nothing chosen, mintd's endpoint and profile, from mintd's config
    monkeypatch.delenv("BUCKET_MINTD_PROFILE")
    rows = {line.split()[0]: line.split(None, 1)[1] for line in script.run({"settings": "1"})["lines"][3:]}
    assert rows["endpoint"].split() == ["https://s3.example.org", "mintd's", "config", "(storage_endpoint)"]
    assert rows["profile"].split() == ["mintd", "default:", "mintd's", "profile"]


def test_settings_say_when_there_is_no_config_file(bucket_settings):
    lines = script.run({"settings": "1"})["lines"]
    assert lines[0] == f"config file: {bucket_settings} (environment variable BUCKET_CONFIG; not there, so it sets nothing)"


# ---- .dta, .parquet and CSV files read as one ------------------------------------------------

CSV = b"x,s\n4,d\n5,e\n"


def _mixed(s3, bucket, tmp_path, folder="mix"):
    """A folder of a Parquet file, a .dta file, a CSV file and a file of another type; the
    versions of the first three."""
    bodies = {f"{folder}/a.parquet": _parquet(tmp_path, SMALL), f"{folder}/b.dta": _dta_header(118, 3, 2),
              f"{folder}/c.csv": CSV}
    versions = {key: s3.put_object(Bucket=bucket, Key=key, Body=body)["VersionId"] for key, body in bodies.items()}
    s3.put_object(Bucket=bucket, Key=f"{folder}/readme.txt", Body=b"not data")
    return versions, {key: len(body) for key, body in bodies.items()}


def test_a_folder_of_dta_parquet_and_csv_files_is_read_in_parts(s3, bucket, endpoint, tmp_path):
    _, sizes = _mixed(s3, bucket, tmp_path)
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/mix/", allfiles="1"))
    size = sum(sizes.values())
    assert (result["rc"], result["nfiles"], result["size"], result["fetched"], result["cached"]) == (0, 3, size, size, 0)
    assert (result["url"], result["path"], result["ext"], result["version"]) == ("s3://vers/mix/", "", "", "")
    pq, dta, csv = result["parts"]
    assert (pq["ext"], pq["key"], pq["n"], pq["labels"], pq["empty"]) == (".parquet", "", 1, ["a.parquet"], 0)
    assert _columns(pq["path"]) == ["x", "s", "v", "_source"] and len(_rows(pq["path"])) == 3
    assert (dta["ext"], dta["key"], dta["labels"]) == (".dta", "mix/b.dta", ["b.dta"])
    assert (csv["ext"], csv["key"], Path(csv["path"]).read_bytes()) == (".csv", "mix/c.csv", CSV)
    assert dta["path"] == str(tmp_path / "run" / "vers" / "mix" / "b.dta")
    assert result["lines"] == ["(left out 1 file that is not .dta, .parquet or .csv: readme.txt)"]
    memory = script.finalize(pq["path"], str(tmp_path / "f.parquet"), "").memory + sizes["mix/b.dta"] + sizes["mix/c.csv"]
    assert result["loading"] == f"(loading 7 rows from 3 files, about {script.human_size(memory)} in Stata)"
    assert result["summary"] == (f"bucket: s3://vers/mix/ (1 Parquet file, 1 .dta file and 1 CSV file, "
                                 f"{script.human_size(size)}, fetched {script.human_size(size)})")
    assert os.path.isdir(result["partsdir"]) and result["vars"] == ""


def test_a_varlist_on_a_folder_reads_its_dta_files_too(s3, bucket, endpoint, tmp_path):
    _mixed(s3, bucket, tmp_path)
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/mix/", usingform="1", vars="s w*"))
    pq = result["parts"][0]
    # w* is in none of the Parquet files: it selects nothing there, and Stata looks for it in the others
    assert _columns(pq["path"]) == ["s", "_source"] and result["matched"] == "s" and result["vars"] == "s w*"
    assert result["loading"].endswith("at most " + result["memory"] + " in Stata)")
    # a varlist none of the Parquet files has: their rows, with only _source
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/mix/", usingform="1", vars="w"))
    assert _columns(result["parts"][0]["path"]) == ["_source"] and result["matched"] == ""


def test_where_with_dta_or_csv_files_is_198_and_names_them(s3, bucket, endpoint, tmp_path, s3_calls):
    _mixed(s3, bucket, tmp_path)
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, endpoint, url="s3://vers/mix/", where="x > 1"))
    assert info.value.rc == 198 and str(info.value) == (
        "where() is SQL for Parquet files, and s3://vers/mix/ includes 2 .dta or CSV files (b.dta, c.csv): "
        "leave out where(), give a varlist, and use keep if after loading")
    # a manifest says so before any call to S3
    path = _manifest(tmp_path, ["s3://vers/mix/a.parquet", "s3://vers/mix/b.dta"])
    s3_calls.clear()
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, endpoint, manifest=path, where="x > 1"))
    assert info.value.rc == 198 and "includes 1 .dta or CSV file (b.dta)" in str(info.value) and s3_calls == []


def test_dta_and_csv_files_alone_need_no_parquet_reader(s3, bucket, endpoint, tmp_path):
    for key in ["d/a.dta", "d/b.dta"]:
        s3.put_object(Bucket=bucket, Key=key, Body=_dta_header(117, 12, 74))
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/d/", usingform="1", vars="make", parquet_ok="0"))
    assert [part["key"] for part in result["parts"]] == ["d/a.dta", "d/b.dta"]
    assert result["summary"].startswith("bucket: s3://vers/d/ (2 .dta files, ")
    assert result["loading"].startswith("(loading 148 rows from 2 files, at most ")


def test_dta_and_csv_files_are_cached_and_pinned(s3, bucket, endpoint, tmp_path, s3_calls):
    versions, sizes = _mixed(s3, bucket, tmp_path)
    s3.put_object(Bucket=bucket, Key="mix/b.dta", Body=b"a newer version")
    path = _manifest(tmp_path, [f"s3://vers/{key}\t{version}" for key, version in versions.items()])
    first = script.run(_request(tmp_path, endpoint, manifest=path, cache="1"))
    assert first["cached"] == 0 and first["fetched"] == sum(sizes.values())
    dta = first["parts"][1]
    assert dta["path"] == script.cache_path(str(tmp_path / "cache"), "vers", "mix/b.dta", versions["mix/b.dta"], endpoint=endpoint)
    assert Path(dta["path"]).read_bytes() == _dta_header(118, 3, 2)  # the version the manifest names
    # each file at its version, from the cache: no call to S3
    s3_calls.clear()
    again = script.run(_request(tmp_path, endpoint, manifest=path, cache="1", profile="nosuch"))
    assert s3_calls == [] and (again["cached"], again["fetched"], again["size"]) == (1, 0, first["size"])
    assert again["summary"].endswith(", from the cache)")
    # a different endpoint misses the cache
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, "http://127.0.0.1:1", manifest=path, cache="1"))
    assert info.value.rc == 677


def test_a_dta_files_md5_in_a_manifest_is_checked(s3, bucket, endpoint, tmp_path):
    _mixed(s3, bucket, tmp_path)
    good = _manifest(tmp_path, [f"s3://vers/mix/b.dta\t\t{_md5(_dta_header(118, 3, 2))}", "s3://vers/mix/c.csv"], "good.txt")
    assert script.run(_request(tmp_path, endpoint, manifest=good))["nfiles"] == 2
    bad = _manifest(tmp_path, [f"s3://vers/mix/b.dta\t\t{'0' * 32}", "s3://vers/mix/c.csv"], "bad.txt")
    with pytest.raises(BucketError) as info:
        script.run(_request(tmp_path, endpoint, manifest=bad, usingform="0", vars="x"))
    assert info.value.rc == 639 and "s3://vers/mix/b.dta" in str(info.value)


def test_keys_written_the_same_way_on_disk_get_a_folder_each(s3, bucket, endpoint, tmp_path):
    # mirror_path writes ` and $ as _, so these two keys would share a local file
    s3.put_object(Bucket=bucket, Key="m/a$b.csv", Body=b"x\n1\n")
    s3.put_object(Bucket=bucket, Key="m/a`b.csv", Body=b"x\n2\n")
    result = script.run(_request(tmp_path, endpoint, url="s3://vers/m/", allfiles="1"))
    paths = [part["path"] for part in result["parts"]]
    assert len(set(paths)) == 2 and sorted(Path(p).read_bytes() for p in paths) == [b"x\n1\n", b"x\n2\n"]


def test_the_result_lists_the_parts(tmp_path):
    parts = [{"ext": ".parquet", "path": "/r/p.parquet", "key": "", "empty": 0, "n": 4, "labels": ["a", "b", "c"]},
             {"ext": ".dta", "path": "/r/x.dta", "key": 'k"$x.dta', "empty": 0, "n": 1, "labels": ["x.dta"]}]
    script.write_result(str(tmp_path / "res.do"), {"rc": 0, "parts": parts, "vars": "a b*", "matched": "a",
                                                   "label": "s3://b/f/", "partsdir": "/r/_parts", "generate": "file"})
    text = (tmp_path / "res.do").read_text()
    for line in ['local s3nparts : display "2"', 'local s3vars : display "a b*"', 'local s3part1n : display "4"',
                 'local s3part1l3 : display "c"', 'local s3part2key : display "k" char(34) char(36) "x.dta"',
                 'local s3part2ext : display ".dta"', 'local s3partsdir : display "/r/_parts"',
                 'local s3generate : display "file"']:
        assert line in text


# ---- generate() --------------------------------------------------------------------------


def test_generate_names_the_column_that_says_which_file_each_row_came_from(s3, bucket, endpoint, tmp_path):
    _core(s3, bucket, tmp_path, readme=False)
    request = _request(tmp_path, endpoint, url="s3://vers/core/", where="state = 'CT'", generate="file")
    assert _columns(script.run(request)["dest"])[-1] == "file"
    assert _columns(script.run(dict(request, allfiles="1", where=""))["dest"])[-1] == "file"
    _mixed(s3, bucket, tmp_path)
    assert script.run(_request(tmp_path, endpoint, url="s3://vers/mix/", allfiles="1", generate="file"))["generate"] == "file"
    # a column of that name in the files is rc 110, whatever its case
    with pytest.raises(BucketError) as info:
        script.run(dict(request, generate="STATE"))
    assert info.value.rc == 110 and str(info.value).endswith("have a column STATE already, the name bucket gives the column "
                                                             "that says which file each row came from: name another with generate()")
    # it is part of what the cache keeps for part of several files: another name is another read
    cached = dict(request, cache="1")
    first = script.run(cached)
    assert first["cached"] == 0 and _columns(first["path"])[-1] == "file"
    assert script.run(cached)["cached"] == 1
    other = script.run(dict(cached, generate=""))
    assert other["cached"] == 0 and _columns(other["path"])[-1] == "_source"


# ---- security hardening --------------------------------------------------------------------


def test_json_request_keeps_newlines_quotes_and_blocks_field_smuggling(tmp_path):
    smuggled_where = "x = 1\nmd5=\ncacheclear=1\r\n\"quoted\"\\path\u2028café\x00\x07"
    payload = {
        "url": "s3://b/k\nmd5=deadbeef.parquet",
        "where": smuggled_where,
        "md5": "0" * 32,
        "cacheclear": "0",
    }
    req = tmp_path / "req.json"
    req.write_text(json.dumps(payload, ensure_ascii=False) + "\n", encoding="utf-8")
    parsed = script.read_request(str(req))
    assert parsed == payload
    assert parsed["md5"] == "0" * 32
    assert parsed["cacheclear"] == "0"
    assert parsed["where"] == smuggled_where

    # malformed JSON or non-string values are rejected with rc 198
    for bad in ("{not valid json", '{"url": 123}', '{"url": ["a"]}', '{"a": null}'):
        req.write_text(bad, encoding="utf-8")
        with pytest.raises(BucketError) as info:
            script.read_request(str(req))
        assert info.value.rc == 198


def test_duckdb_hardening_blocks_local_reads_urls_and_config_changes(tmp_path):
    raw = tmp_path / "data.parquet"
    duckdb.execute(f"COPY ({SMALL}) TO '{raw}' (FORMAT parquet)")
    secret = tmp_path / "secret.txt"
    secret.write_text("TOP_SECRET_VALUE\n", encoding="utf-8")
    secret_sql = str(secret).replace("'", "''")

    # _connect locks configuration and disables external access / extension loading
    duck, fsspec = script._engine()
    con = script._connect(duck, script._sources(fsspec, None, [str(raw)]), allowed_paths=(str(tmp_path / "out.parquet"),))
    try:
        for stmt in (
            "SET autoinstall_known_extensions = true",
            "SET autoload_known_extensions = true",
            "SET allow_community_extensions = true",
            "SET enable_external_access = true",
        ):
            with pytest.raises(duckdb.Error):
                con.execute(stmt)
    finally:
        con.close()

    # where() cannot read local files via read_text/read_csv or fetch remote httpfs URLs
    attempts = [
        f"x = 1 AND length(read_text('{secret_sql}')) > 0",
        f"x IN (SELECT 1 FROM read_csv('{secret_sql}'))",
        "x IN (SELECT 1 FROM read_parquet('https://example.invalid/data.parquet'))",
    ]
    for i, expr in enumerate(attempts):
        dest = tmp_path / f"out_{i}.parquet"
        with pytest.raises(BucketError) as info:
            script.query([str(raw)], str(dest), ["x"], expr, url="s3://b/data.parquet")
        assert info.value.rc in (111, 198)
        assert "TOP_SECRET_VALUE" not in str(info.value)
        assert not dest.exists()


@pytest.mark.skipif(os.name == "nt", reason="POSIX modes, ownership, and symlinks")
def test_cache_dir_and_temp_file_symlink_and_ownership_checks(tmp_path, monkeypatch):
    cachedir = tmp_path / "cache"
    cachedir.mkdir(mode=0o700)
    cid = script.cache_id("b", "k.dta", "v1", endpoint="https://store.example")
    outside = tmp_path / "outside"
    outside.mkdir()

    # symlink as cache entry folder: rejected for both reads and writes
    (cachedir / cid).symlink_to(outside)
    assert not script._verify_cache_dir(str(cachedir), cid)
    with pytest.raises(BucketError) as info:
        script._cache_folder(str(cachedir), cid)
    assert info.value.rc == 672
    (cachedir / cid).unlink()

    # symlink as .bucket-cache marker: refused without overwriting target
    (cachedir / cid).mkdir(mode=0o700)
    target = outside / "precious.txt"
    target.write_text("keep")
    (cachedir / cid / script.CACHE_MARKER).symlink_to(target)
    with pytest.raises(BucketError) as info:
        script._cache_folder(str(cachedir), cid)
    assert info.value.rc == 672
    assert target.read_text() == "keep"
    (cachedir / cid / script.CACHE_MARKER).unlink()

    # foreign-owned cache directory: rejected by _verify_cache_dir and _cache_folder
    monkeypatch.setattr(os, "getuid", lambda: os.stat(cachedir / cid).st_uid + 1)
    assert not script._verify_cache_dir(str(cachedir), cid)
    with pytest.raises(BucketError) as info:
        script._cache_folder(str(cachedir), cid)
    assert info.value.rc == 672
    monkeypatch.undo()

    # symlink as rundir is rejected by run()
    run_link = tmp_path / "run_link"
    run_link.symlink_to(outside)
    with pytest.raises(BucketError) as info:
        script.run({"rundir": str(run_link), "settings": "1"})
    assert info.value.rc == 672

    # symlink as result file is rejected by write_result() and main() without clobbering target
    res_link = tmp_path / "res_link.do"
    res_link.symlink_to(target)
    with pytest.raises(BucketError) as info:
        script.write_result(str(res_link), {"rc": 0})
    assert info.value.rc == 672
    assert target.read_text() == "keep"
    req_file = tmp_path / "req.json"
    req_file.write_text('{"settings":"1"}\n', encoding="utf-8")
    assert script.main(["bucket_script", str(req_file), str(res_link)]) == 1
    assert target.read_text() == "keep"

    # symlink as request file is rejected by main()
    req_link = tmp_path / "req_link.json"
    req_link.symlink_to(req_file)
    real_res = tmp_path / "real_res.do"
    real_res.write_text("")
    assert script.main(["bucket_script", str(req_link), str(real_res)]) == 0
    assert 'local s3rc : display "672"' in real_res.read_text()


def test_part_sidecar_atomic_concurrent_write_and_corrupt_miss(tmp_path):
    raw = tmp_path / "small.parquet"
    duckdb.execute(f"COPY ({SMALL}) TO '{raw}' (FORMAT parquet)")
    cachedir = tmp_path / "cache"
    cid = script.part_cache_id([("b", "x.parquet", "v1")], ["x"], "x > 1", endpoint="https://store.example")
    path = script._in_cache(str(cachedir), cid, "b", "x.parquet")
    sidecar_meta = {"size": raw.stat().st_size}

    # two concurrent writers atomically populate the part cache and sidecar
    barrier = threading.Barrier(2, timeout=15)
    errors = []

    def worker(i):
        try:
            barrier.wait()
            script.query_into_cache([str(raw)], str(cachedir), cid, path, sidecar_meta, ["x"], "x > 1",
                                    client=None, keys=None, url="s3://b/x.parquet",
                                    scratch=str(tmp_path / f"scratch_{i}"))
        except BaseException as exc:
            errors.append(exc)

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(2)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert errors == []
    sidecar_path = cachedir / cid / script.PART_SIDECAR
    assert sidecar_path.is_file()
    assert not list((cachedir / cid).glob(".bucket-part.*.tmp"))
    if os.name != "nt":
        assert stat.S_IMODE(sidecar_path.stat().st_mode) == 0o600
    loaded = script.part_from_cache(str(cachedir), cid, path)
    assert loaded is not None and loaded["size"] == raw.stat().st_size and loaded["columns_in_file"] == 3

    # corrupt JSON or invalid field types gracefully produce a cache miss (None)
    bad_sidecars = [
        "{not json",
        "[]",
        json.dumps({"size": True, "columns_in_file": 3, "notes": [], "matched": []}),
        json.dumps({"size": "5", "columns_in_file": 3, "notes": [], "matched": []}),
        json.dumps({"size": 5, "columns_in_file": False, "notes": [], "matched": []}),
        json.dumps({"size": 5, "columns_in_file": 3, "notes": "not-a-list", "matched": []}),
        json.dumps({"size": 5, "columns_in_file": 3, "notes": [1], "matched": []}),
        json.dumps({"size": 5, "columns_in_file": 3, "notes": [], "matched": [2]}),
    ]
    for content in bad_sidecars:
        sidecar_path.write_text(content, encoding="utf-8")
        assert script.part_from_cache(str(cachedir), cid, path) is None

    if os.name != "nt":
        # symlinked sidecar or cached file also misses cleanly
        real_sidecar = tmp_path / "real_sidecar.json"
        real_sidecar.write_text(json.dumps({"size": 5, "columns_in_file": 3, "notes": [], "matched": []}))
        sidecar_path.unlink()
        sidecar_path.symlink_to(real_sidecar)
        assert script.part_from_cache(str(cachedir), cid, path) is None


def test_cross_host_cache_isolation(aws_home, tmp_path, monkeypatch):
    # cache_id and part_cache_id differ across hosts, while normalizing case/trailing slash/userinfo
    id_a = script.cache_id("b", "k.dta", "v1", endpoint="https://store-a.example")
    id_b = script.cache_id("b", "k.dta", "v1", endpoint="https://store-b.example")
    id_a_norm = script.cache_id("b", "k.dta", "v1", endpoint="HTTPS://user:pw@STORE-A.EXAMPLE/")
    assert id_a != id_b
    assert id_a == id_a_norm

    pid_a = script.part_cache_id([("b", "k.parquet", "v1")], ["x"], "x > 1", endpoint="https://store-a.example")
    pid_b = script.part_cache_id([("b", "k.parquet", "v1")], ["x"], "x > 1", endpoint="https://store-b.example")
    assert pid_a != pid_b

    # _cache_endpoint resolves explicit host, env vars, profile endpoint_url, or default AWS
    (aws_home / "config").write_text("[profile custom]\nregion = us-east-1\nendpoint_url = https://PROFILE.EXAMPLE/\n")
    cfg = script.Config({})
    assert script._cache_endpoint(cfg, "https://Explicit.Example/", "") == "https://explicit.example"
    assert script._cache_endpoint(cfg, "", "custom") == "https://profile.example"
    assert script._cache_endpoint(cfg, "", "") == "https://s3.amazonaws.com"
    monkeypatch.setenv("AWS_ENDPOINT_URL_S3", "https://Env.Example/")
    assert script._cache_endpoint(cfg, "", "") == "https://env.example"
    monkeypatch.delenv("AWS_ENDPOINT_URL_S3")

    # runtime isolation: cached file for store-a hits offline on store-a, misses on store-b
    cachedir = tmp_path / "cache"
    cid_a = script.cache_id("b", "x.csv", "v1", endpoint="https://store-a.example")
    path_a = Path(script.cache_path(str(cachedir), "b", "x.csv", "v1", endpoint="https://store-a.example"))
    script._cache_folder(str(cachedir), cid_a)
    path_a.parent.mkdir(parents=True, exist_ok=True)
    path_a.write_bytes(b"a\n1\n")

    calls = []

    def fail_if_called(*args, **kwargs):
        calls.append(args)
        raise RuntimeError("network should not be called on cache hit")

    monkeypatch.setattr(script, "make_client", fail_if_called)
    hit = script.run({"url": "s3://b/x.csv", "version": "v1", "cache": "1", "endpoint": "https://store-a.example",
                      "profile": "nosuch", "rundir": str(tmp_path / "run"), "g_cache": str(cachedir)})
    assert hit["cached"] == 1 and hit["dest"] == str(path_a) and calls == []

    # switching to store-b must miss the cache and try to contact store-b
    with pytest.raises(BucketError):
        script.run({"url": "s3://b/x.csv", "version": "v1", "cache": "1", "endpoint": "https://store-b.example",
                    "rundir": str(tmp_path / "run2"), "g_cache": str(cachedir)})
    assert len(calls) == 1 and calls[0][0] == "https://store-b.example"


def test_redact_url_and_explain_strip_credentials_query_and_fragment():
    assert script._redact_url("https://user:p@ss/word@store.example/bucket?X-Amz-Signature=abc#frag") == \
        "https://store.example/bucket"
    assert script._redact_url("https://user:a/b/c@store.example:9000/p/q?k=1&m=2#top") == \
        "https://store.example:9000/p/q"
    assert script._redact_url("http://user:pw@127.0.0.1:9000/?token=secret#h") == \
        "http://127.0.0.1:9000/"
    assert script._redact_url("https://store.example/path?sig=1#frag") == "https://store.example/path"
    assert script._redact_url("https://host/path?email=a@b.com") == "https://host/path"
    assert script._redact_url("https://host:9000/path?email=a@b.com#sec@1") == "https://host:9000/path"
    assert script._redact_url("https://[::1]:9000/path?email=a@b.com") == "https://[::1]:9000/path"
    # passwords containing '?' or '#' must not leak 'user:<prefix>'
    assert script._redact_url("https://user:s?cr@s3.wasabisys.com/bucket") == \
        "https://s3.wasabisys.com/bucket"
    assert script._redact_url("https://user:s#cr@s3.wasabisys.com/bucket") == \
        "https://s3.wasabisys.com/bucket"
    assert script._redact_url("https://user:?cr@s3.wasabisys.com/bucket") == \
        "https://s3.wasabisys.com/bucket"
    assert script._redact_url("https://user:s?cr@s3.wasabisys.com:9000/bucket?sig=secret#frag") == \
        "https://s3.wasabisys.com:9000/bucket"
    assert script._redact_url("https://user:s#cr@[::1]:9000/bucket?sig=secret#frag") == \
        "https://[::1]:9000/bucket"
    # invalid IPv6 brackets in password hitting urlsplit ValueError branch
    assert script._redact_url("https://user:s[?cr@s3.wasabisys.com/bucket?sig=secret#frag") == \
        "https://s3.wasabisys.com/bucket"
    assert script._redact_url("https://user:s[#cr@s3.wasabisys.com/bucket") == \
        "https://s3.wasabisys.com/bucket"
    assert script._redact_url("") == ""

    for bad_raw in (
        "https://alice:s?cr@store.example/p?sig=TOPSECRET#frag",
        "https://alice:s#cr@store.example/p?sig=TOPSECRET#frag",
    ):
        with pytest.raises(BucketError) as bad_info:
            script._check("endpoint", bad_raw, "config file")
        assert bad_info.value.rc == 198
        assert "alice" not in str(bad_info.value) and "https://store.example/p" in str(bad_info.value)
        err = script.explain(RuntimeError(f"failed {bad_raw}"), "s3://b/x.dta", endpoint=bad_raw)
        assert "alice" not in str(err) and "https://store.example/p" in str(err)

    raw = "https://alice:p@ss/word@store.example/p?X-Amz-Signature=TOPSECRET#frag"
    # explain() redacts both endpoint argument and any URLs inside the exception text
    for exc in (
        bx.EndpointConnectionError(endpoint_url=raw, error="refused"),
        ValueError(f"Invalid endpoint: {raw}"),
        bx.BotoCoreError(),
        RuntimeError(f"failed talking to {raw}"),
    ):
        err = script.explain(exc, "s3://b/x.dta", endpoint=raw)
        msg = str(err)
        for secret in ("alice", "p@ss", "word", "TOPSECRET", "#frag"):
            assert secret not in msg
        if not isinstance(exc, bx.BotoCoreError):
            assert "https://store.example/p" in msg

    # _check("endpoint", ...) rejects embedded credentials/query/fragment and redacts them
    with pytest.raises(BucketError) as info:
        script._check("endpoint", raw, "config file")
    assert info.value.rc == 198
    for secret in ("alice", "p@ss", "word", "TOPSECRET", "#frag"):
        assert secret not in str(info.value)


def test_mintd_defaults_require_valid_host_before_returning_profile(aws_home):
    # [mintd] profile exists in credentials, but mintd's config omits storage_endpoint -> no profile
    (aws_home / "mintd").mkdir(exist_ok=True)
    with open(aws_home / "credentials", "a") as f:
        f.write("[mintd]\naws_access_key_id = testing\naws_secret_access_key = testing\n")
    (aws_home / "mintd" / "config.yaml").write_text("registry_url: https://example.org/registry\n")
    assert _mintd_defaults() == ("", "")

    # blank storage_endpoint -> no profile either
    (aws_home / "mintd" / "config.yaml").write_text("storage_endpoint: '   '\n")
    assert _mintd_defaults() == ("", "")

    # invalid storage_endpoint in mintd's config is rejected with rc 198 (and credentials redacted)
    (aws_home / "mintd" / "config.yaml").write_text("storage_endpoint: not-a-url\n")
    with pytest.raises(BucketError) as info:
        _mintd_defaults()
    assert info.value.rc == 198 and "not a URL" in str(info.value)

    (aws_home / "mintd" / "config.yaml").write_text("storage_endpoint: https://user:secretpw@store.example\n")
    with pytest.raises(BucketError) as info:
        _mintd_defaults()
    assert info.value.rc == 198 and "secretpw" not in str(info.value)


@pytest.mark.parametrize("bad_opts", [
    'where("x > 1")"\' clear',
    "where({a})",
    "where(a})",
    "where(`x')",
    "where($HOME)",
    "where(a\\b)",
    "where(a\nb)",
    "where(a\rb)",
    "where(a\x00b)",
    "where(a\x7fb)",
])
def test_listing_omits_links_for_unsafe_opts(bad_opts):
    files = [S3Object("b", "d/a.parquet", 10), S3Object("b", "d/b.parquet", 20)]
    lines = script.listing_smcl("s3://b/d/", files, False, "bucket", bad_opts)
    assert all("{stata" not in line for line in lines)
    assert lines[0].startswith("  a.parquet") and lines[1].startswith("  b.parquet")


@pytest.mark.parametrize("bad_cmd", [
    'bucket "x"', "bucket `x'", "bucket $x", "bucket a\\b", "bucket {x}", "bucket x\ny",
])
def test_listing_omits_links_for_unsafe_command(bad_cmd):
    files = [S3Object("b", "d/a.parquet", 10)]
    lines = script.listing_smcl("s3://b/d/", files, False, bad_cmd, 'where("x > 1") clear')
    assert all("{stata" not in line for line in lines)


def test_listing_allows_double_quotes_in_where_option():
    files = [S3Object("b", "d/a.parquet", 10)]
    lines = script.listing_smcl("s3://b/d/", files, False, "bucket", 'where("x > 1") clear')
    assert lines[0].startswith('  {stata `"bucket "s3://b/d/a.parquet", where("x > 1") clear"\':a.parquet}')


def test_safe_name_strips_control_chars_and_windows_reserved_names():
    # control chars stripped on Unix as well as Windows
    assert script._safe_name("a\nb\rc\x00d\x1fe\x7f.csv", windows=False) == "a_b_c_d_e_.csv"
    assert script._safe_name("a\nb\rc\x00d\x1fe\x7f.csv", windows=True) == "a_b_c_d_e_.csv"
    # Windows reserved device names (with or without extensions/trailing spaces/mixed case) are prefixed
    for raw, expected in [
        ("CON", "_CON"),
        ("nul.csv", "_nul.csv"),
        ("NUL.csv", "_NUL.csv"),
        ("COM1.parquet", "_COM1.parquet"),
        ("lpt9.dta", "_lpt9.dta"),
        ("PRN .txt", "_PRN .txt"),
        ("aux", "_aux"),
        ("normal.csv", "normal.csv"),
    ]:
        assert script._safe_name(raw, windows=True) == expected
    # on Unix, CON/NUL are ordinary file names
    assert script._safe_name("CON", windows=False) == "CON"


def test_read_range_rejects_non_206_and_oversized_responses_without_oom():
    _, fsspec = script._engine()
    obj = S3Object("b", "big.parquet", 1000, "v1")

    # non-206 response for a partial range request is rejected without reading the full stream
    class Non206Body:
        def __init__(self):
            self.read_calls = []
            self.closed = False

        def read(self, n=-1):
            self.read_calls.append(n)
            return b"x" * 1000

        def close(self):
            self.closed = True

    body1 = Non206Body()

    class FakeClient200:
        def get_object(self, **kwargs):
            return {"Body": body1, "ContentLength": 1000, "ResponseMetadata": {"HTTPStatusCode": 200}}

    src1 = script._sources(fsspec, FakeClient200(), [obj])
    with pytest.raises(BucketError) as info:
        src1.read_range(0, 10, 50)
    assert info.value.rc == 677 and "HTTP 200" in str(info.value)
    assert body1.closed and body1.read_calls == []

    # 206 response returning more bytes than requested reads at most length+1 bytes and errors
    class OversizedBody:
        def __init__(self):
            self.read_calls = []
            self.closed = False

        def read(self, n=-1):
            self.read_calls.append(n)
            return b"x" * (n if n >= 0 else 10_000_000)

        def close(self):
            self.closed = True

    body2 = OversizedBody()

    class FakeClientBig:
        def get_object(self, **kwargs):
            return {"Body": body2, "ContentLength": 50, "ResponseMetadata": {"HTTPStatusCode": 206}}

    src2 = script._sources(fsspec, FakeClientBig(), [obj])
    with pytest.raises(BucketError) as info:
        src2.read_range(0, 10, 50)
    assert info.value.rc == 677 and "more than the 50 bytes requested" in str(info.value)
    assert body2.closed and body2.read_calls == [51]


def test_download_passes_ifmatch_on_unversioned_object(tmp_path):
    client = boto3.client("s3", region_name="us-east-1", aws_access_key_id="x", aws_secret_access_key="x")
    stub = Stubber(client)
    stub.activate()
    stub.add_response(
        "get_object",
        {"Body": io.BytesIO(b"hello world")},
        {"Bucket": "plain", "Key": "d/x.dta", "IfMatch": '"abc123"'},
    )
    dest = tmp_path / "x.dta"
    obj = S3Object("plain", "d/x.dta", 11, version_id="", etag='"abc123"')
    script.download(client, obj, str(dest))
    stub.assert_no_pending_responses()
    assert dest.read_bytes() == b"hello world"


def test_dta_shape_handles_truncated_headers_without_crashing(tmp_path):
    truncated_cases = [
        b"<stata_dta><header><release>118</release><byteorder>LSF</byteorder><K>",
        b"<stata_dta><header><release>118</release><byteorder>LSF</byteorder><K>\x01",
        b"<stata_dta><header><release>118</release><byteorder>LSF</byteorder><K>\x01\x00</K><N>\x01\x02",
        b"<stata_dta><header><release>119</release><byteorder>MSF</byteorder><K>\x00\x01",
        b"<stata_dta><header><release>117</release><byteorder>LSF</byteorder><K>\x01\x00</K><N>",
    ]
    for i, raw in enumerate(truncated_cases):
        p = tmp_path / f"trunc_{i}.dta"
        p.write_bytes(raw)
        assert script.dta_shape(str(p)) is None


def test_list_all_caps_excessive_object_counts(monkeypatch):
    monkeypatch.setattr(script, "MAX_FOLDER_FILES", 5)

    class FakePaginator:
        def paginate(self, **kwargs):
            yield {"Contents": [{"Key": f"d/{i}.parquet", "Size": 1} for i in range(4)]}
            yield {"Contents": [{"Key": "d/sub/", "Size": 0}, {"Key": "d/4.parquet", "Size": 1},
                                {"Key": "d/5.parquet", "Size": 1}]}

    class FakeClient:
        def get_paginator(self, name):
            assert name == "list_objects_v2"
            return FakePaginator()

    with pytest.raises(BucketError) as info:
        script.list_all(FakeClient(), "b", "d/")
    assert info.value.rc == 198 and "holds more than 5 files" in str(info.value)


def test_aws_profile_percent_signs_without_interpolation(tmp_path):
    cfg = tmp_path / "config"
    cfg.write_text(
        "[profile pct]\n"
        "endpoint_url = https://example.com/%20bar\n"
        "[profile interp]\n"
        "secret = LEAKED\n"
        "endpoint_url = https://example.com/%(secret)s\n"
    )
    assert script._profile_endpoint(str(cfg), "pct") == "https://example.com/%20bar"
    assert script._profile_endpoint(str(cfg), "interp") == "https://example.com/%(secret)s"

    creds = tmp_path / "credentials"
    creds.write_text("[pct]\naws_access_key_id = a%20b\naws_secret_access_key = %(bad\n")
    assert script._has_profile(str(creds), "pct") is True
    assert script._has_profile(str(creds), "missing") is False
