# Checking the `bucket` command on Windows

`bucket` is built and tested on macOS. The Windows code paths (cmd.exe quoting of the
`shell` call, `uv.exe` discovery, backslash paths, the 260-character path limit) have not
been run. This checklist is for someone with Windows Stata (14 or newer). It takes about
15 minutes.

## Setup

1. Install uv: in PowerShell, `powershell -ExecutionPolicy ByPass -c "irm https://astral.sh/uv/install.ps1 | iex"`.
   Check that `%USERPROFILE%\.local\bin\uv.exe` exists.
2. Copy or clone this folder to a path **with a space in it**, for example
   `C:\Users\you\My Projects\bucket-stata`.
3. In that folder, in cmd.exe: `uv sync`. This makes the dev venv (`.venv\Scripts\python.exe`)
   the tests use for the moto server.

## 1. The offline suite

In Stata:

```stata
cd "C:\Users\you\My Projects\bucket-stata\tests"
do run_all.do
```

- [ ] It ends with `bucket offline tests: N passed, 0 failed, 2 skipped t_uv_found_without_path t_uv_dirs_from_config`
      (those tests are Unix-only).
- [ ] Note whether a console window flashes for each `bucket` call (expected with `shell`).
- [ ] If anything fails, send `run_all.log`, or the Results window, from the first `FAIL:`.

## 2. By hand: a path with spaces, and uv found without BUCKET_UV

Close and reopen Stata (so `BUCKET_UV` is not set), then:

```stata
net install bucket, from("C:\Users\you\My Projects\bucket-stata") replace
which bucket
findfile bucket_script
findfile bucket_script.lock
```

- [ ] `bucket_script` and `bucket_script.lock` are both in `...\ado\plus\b\`.

With your own S3 or Wasabi access. The paths, columns and `where()` conditions below are
placeholders, as in `help bucket`: put in their place PUBLIC files you can read, of the kinds
`tests/README.md` lists for `live.do` (a small Parquet file, a `.dta` file with its S3 version
and md5, a folder of Parquet files and a folder of small `.dta` files), and the endpoint and
profile your access needs.

```stata
bucket "s3://my-bucket/firms/firms.parquet", ///
    endpoint(https://s3.wasabisys.com) profile(mintd) clear
bucket id state using "s3://my-bucket/firms/firms.parquet", ///
    where("year >= 2020") endpoint(https://s3.wasabisys.com) profile(mintd) clear
bucket "s3://my-bucket/firms/firms.dta", ///
    endpoint(https://s3.wasabisys.com) profile(mintd) clear
display c(filename)
```

- [ ] The first call prints the uv notice only if uv has not yet run bucket on this computer (it does not
      come back in a new session); each load prints a `(loading ...)` line, then its `bucket:` line.
- [ ] `c(filename)` is `...\bucket-ST_...\my-bucket\firms\firms.dta`.
- [ ] Afterwards `%TEMP%` holds no `bucket-ST_...` folders (a file `bucket-uv-ready-...` is bucket's marker).
- [ ] Repeat the three calls with Stata's working directory and `c(tmpdir)` on paths with
      spaces (e.g. `cd "C:\Users\you\My Projects"`), and with a Windows user name that has a
      space or a non-ASCII letter if you have one.

Then the cache (the same file twice, then clear it):

```stata
bucket "s3://my-bucket/firms/firms.dta", ///
    version(001794322702037728778-huLnpezVIV) md5(9e107d9d372bb6826bd81d3542a419d6) cache ///
    endpoint(https://s3.wasabisys.com) profile(mintd) clear
display r(cached) "  " r(path)
bucket "s3://my-bucket/firms/firms.dta", ///
    version(001794322702037728778-huLnpezVIV) md5(9e107d9d372bb6826bd81d3542a419d6) cache ///
    endpoint(https://s3.wasabisys.com) profile(mintd) clear
display r(cached)
replace year = 0 in 1
save, replace
bucket cache clear
```

- [ ] The first `display` shows `0` and a path under `%LOCALAPPDATA%\bucket\`; the second shows `1`.
- [ ] `save, replace` fails with rc 608 (the cached file is read-only).
- [ ] `bucket cache clear` reports `(1 file, ...)` with the file's size, and `%LOCALAPPDATA%\bucket` then holds no folders.

Then several files as one, and a file described:

```stata
bucket state using "s3://my-bucket/firms/yearly/", ///
    endpoint(https://s3.wasabisys.com) profile(mintd) clear
tab _source
bucket describe using "s3://my-bucket/firms/firms.parquet", ///
    endpoint(https://s3.wasabisys.com) profile(mintd)
```

- [ ] The first reads every Parquet file in the folder (`r(nfiles)`), and `_source` names those with rows.
- [ ] The second lists the file's columns, with its rows in `r(N)`; `%TEMP%\bucket` again holds no folders.

Then a folder of small `.dta` files (tens of MB in all), and the settings:

```stata
bucket employees year using "s3://my-bucket/firms/monthly/", ///
    endpoint(https://s3.wasabisys.com) profile(mintd) cache clear
tab _source
display c(filename)
bucket employees year using "s3://my-bucket/firms/monthly/", ///
    endpoint(https://s3.wasabisys.com) profile(mintd) cache clear
bucket cache clear
bucket settings
bucket settings uv
```

- [ ] The first reads every `.dta` file in the folder (`r(nfiles)`), with a line for each column some of them lack.
- [ ] `c(filename)` is empty: the files were appended in a frame of their own, and no one file was loaded.
- [ ] The second read says `from the cache`; `bucket cache clear` reports one file for each `.dta` file read.
- [ ] `bucket settings uv` shows your uv and where it came from.
- [ ] `bucket settings` names the config file `%APPDATA%\bucket\config.yaml` and the cache
      `%LOCALAPPDATA%\bucket`, and shows no key or secret.
- [ ] Put `uv: 'C:\Users\you\.local\bin\uv.exe'` (your uv's path) in that config file, run
      `bucket settings` again: the `uv` row says `config file`. Delete the file afterwards.

## 3. Errors

- [ ] `global BUCKET_UV "C:\nope\uv.exe"` then any `bucket`: one line, rc 199. Then `global BUCKET_UV`.
- [ ] Rename `%USERPROFILE%\.local\bin\uv.exe` for a moment (and make sure uv is not on PATH):
      one line saying how to install uv, rc 199. Rename it back.

## What to send back

The ticked list, the Stata version (`about`), the Windows version, and `run_all.log`.
