# `bucket`: read S3 data straight into Stata

`bucket` reads one file from an S3 or S3-compatible bucket (AWS S3, Wasabi, MinIO) into
Stata. From a Parquet file it can fetch just some columns and the rows that match a
condition, instead of downloading the whole file, and it reads a folder of `.dta`, `.parquet` and
`.csv` files as one dataset. It can also read a given S3 version, check the file's md5, describe
a Parquet file from its footer, and keep what it reads in a local cache so the same version is
not downloaded twice. A config file can change its defaults.

The examples read a made-up dataset of firms, with columns such as `id`, `state` and `year`, from
a bucket called `my-bucket`: `firms/firms.dta`, `firms/firms.parquet`, and two folders,
`firms/yearly/` (a Parquet file for each year) and `firms/monthly/` (a `.dta` file for each month).

```stata
. bucket "s3://my-bucket/firms/firms.dta", ///
      endpoint(https://s3.wasabisys.com) profile(mintd) clear
(the bucket command runs its Python part with uv; a first run on this computer installs Python and packages, which can take a minute)
(loading 3,142 rows of 19 columns, about 191.8 KB in Stata)
bucket: s3://my-bucket/firms/firms.dta (191.8 KB, S3 version 001794322702037728778-huLnpezVIV)

. bucket id state year using "s3://my-bucket/firms/firms.parquet", ///
      where("year >= 2020") endpoint(https://s3.wasabisys.com) profile(mintd) clear
(loading 3,340 rows of 3 columns, about 140.3 KB in Stata)
bucket: s3://my-bucket/firms/firms.parquet (229.2 KB file, fetched 18.5 KB, 3 of 12 columns, S3 version 001792787888596505925-7bcMw64SlS)
```

The note about a first run shows until uv has set up Python and packages for this release of
`bucket`; the `(loading ...)` line says, before Stata loads anything, how much is coming.

Full documentation is in Stata: `help bucket`.

## Prerequisites

| You need | Why | How |
|---|---|---|
| Stata 14 or newer | the ado-file | tested only on StataNow 19.5 |
| a Parquet reader, for `.parquet` files | Stata loads the data | StataNow has `import parquet`; otherwise `ssc install pq` |
| **uv** | runs the `bucket` command's Python part | macOS/Linux: `curl -LsSf https://astral.sh/uv/install.sh \| sh` (or `brew install uv`); Windows (PowerShell): `powershell -ExecutionPolicy ByPass -c "irm https://astral.sh/uv/install.ps1 \| iex"` |
| internet, the first time | uv downloads Python and the pinned packages | later runs reuse them |
| credentials for the bucket | S3 access | a profile in `~/.aws/credentials`, or mintd set up (`mintd config setup`), which `bucket` then uses by default |

You do **not** need to install Python, run pip, or use `python set exec`: uv fetches a
suitable Python (3.11+) and the exact packages in `bucket_script.lock` (boto3, duckdb, fsspec)
on first use, separate from any Python you already have.

## Install

In Stata, point `net install` at this folder (the one holding `stata.toc`):

```stata
net install bucket, from("/path/to/bucket-stata") replace
help bucket
```

This puts four files in your `PLUS/b/` folder: `bucket.ado`, `bucket.sthlp`, `bucket_script` and
`bucket_script.lock`. To update, run the same command again and restart Stata. To remove,
`ado uninstall bucket`.

Check it works with a file you can read. With mintd set up, no options are needed:

```stata
bucket "s3://my-bucket/firms/firms.parquet", clear
```

The first call takes up to a minute while uv installs Python and packages; later calls take
about a second. `bucket` notes the wait until that first run has worked.

**If Stata cannot find uv.** `bucket` looks for uv in `BUCKET_UV`, then at `uv` in the
[config file](#the-config-file), then on `PATH`, then in the folders of `uv_dirs`, by default
`~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin` (Windows: `%USERPROFILE%\.local\bin`).
Stata started from the macOS Dock does not see your shell's `PATH`, so if uv lives elsewhere,
put `uv: /path/to/uv` in the config file, or add this to your `profile.do`:

```stata
global BUCKET_UV "/path/to/uv"
```

**mintd's settings are the default.** With no endpoint or profile set (by `endpoint()`,
`profile()` or the config file), and no AWS profile, keys or endpoint chosen in the
environment, `bucket` uses mintd's endpoint (from `~/.config/mintd/config.yaml`) and the
`[mintd]` profile. Set either to choose for yourself; mintd's keys are then never sent to an
endpoint you chose.

**Typing `endpoint()` every time, without mintd.** Set it once in the AWS profile, in
`~/.aws/config`:

```ini
[profile wasabi]
endpoint_url = https://s3.wasabisys.com
```

## A pinned version, an md5 check and the cache

```stata
. bucket "s3://my-bucket/firms/firms.dta", ///
      version(001794322702037728778-huLnpezVIV) md5(9e107d9d372bb6826bd81d3542a419d6) cache clear
bucket: s3://my-bucket/firms/firms.dta (191.8 KB, S3 version 001794322702037728778-huLnpezVIV)

. (the same command again)
bucket: s3://my-bucket/firms/firms.dta (191.8 KB, S3 version 001794322702037728778-huLnpezVIV, from the cache)

. bucket cache clear
bucket: cleared the cache in /Users/you/.cache/bucket (1 file, 191.8 KB)
```

- `version(ID)` reads that S3 version instead of the latest. A version that is not there is
  rc 601.
- `md5(HASH)` checks the downloaded file. On a mismatch the file is deleted, nothing is cached,
  and the rc is 639. For a file uploaded in one part, S3's ETag is its md5.
- `cache` keeps whole files, one for each bucket, key and S3 version, in `~/.cache/bucket`
  (Windows: `%LOCALAPPDATA%\bucket`; set the global or environment variable `BUCKET_CACHE` to
  use another folder). Part of a Parquet file (a varlist or `where()`) is kept too, one for each
  version, varlist and `where()`. With `version()`, a cached file is read with no call to S3 at
  all. Files from a bucket without versions are never cached. `r(cached)` says whether the data
  came from the cache, and `r(path)` is the cached file (else the temporary file loaded).
  Cached files are read-only, and only you can read them.
- `bucket cache clear` deletes what `bucket` put in the cache folder, and nothing else.

## Several files as one, a manifest, and describe

```stata
. bucket id type name city zip state year using ///
      "s3://my-bucket/firms/yearly/", where("state = 'CT'") clear
column id is VARCHAR in 15 files and BIGINT in 3 files (firms_2020.parquet, firms_2021.parquet, firms_2022.parquet): read as VARCHAR (a string in Stata)
column type is DOUBLE in 15 files and VARCHAR in 3 files (firms_2020.parquet, firms_2021.parquet, firms_2022.parquet): read as VARCHAR (a string in Stata)
(loading 1,246,500 rows of 8 columns, about 249.3 MB in Stata)
bucket: s3://my-bucket/firms/yearly/ (18 Parquet files, 8.5 GB, fetched 1.9 GB, 7 of 82 columns)

. bucket employees year using "s3://my-bucket/firms/monthly/", clear
(loading 697,955 rows from 24 files, at most 41.8 MB in Stata)
column employees is not in 3 files (firms_2023_01.dta, firms_2023_02.dta, firms_2023_03.dta): missing for their rows
bucket: s3://my-bucket/firms/monthly/ (24 .dta files, 41.8 MB, fetched 41.8 MB)
```

- **A folder.** With a varlist, `where()` or `allfiles`, `bucket` reads every `.dta`, `.parquet`
  and `.csv` file under a folder as one dataset, each file pinned to the S3 version it saw, and
  adds `_source`, each row's S3 key (`generate(newvar)` names it otherwise, as `append`'s
  `generate()` does; a column of that name in the files is rc 110). Files of other types are
  left out, with a line saying so.
  Without any of the three, a folder of several files is listed, with their total size and how
  to read part of the largest. `r(nfiles)` is the number of files read.
  - **Parquet files** are read in one query, which fetches only the columns and row groups
    needed. `allfiles` reads them whole.
  - **`.dta` and CSV files** are downloaded whole (pinned, md5-checked when a manifest gives the
    md5, and cached with `cache`), loaded one by one with the varlist (`use varlist using` for a
    `.dta` file), and appended in Stata. In Stata 16 or newer that happens in a frame of its own,
    which then takes the place of the frame in use, so the data in memory are never copied, and
    stay as they were if a file cannot be read. Before Stata 16, the data in memory are
    preserved while the files are appended.
  - **`where()` is SQL, for Parquet files only.** With `.dta` or CSV files among the files read,
    it is rc 198, naming them: read them with a varlist, then `keep if`.
  - **Types and columns.** `bucket` says which columns differ in type between the files, and the
    type it reads them as, and which columns some files lack (missing for their rows). A column
    that is numeric in some files and a string in others is read as a string, each number as
    the shortest text that reads back as the same number, so no value is lost.
  - **Labels** follow `append`: a variable keeps the variable label and value label of the first
    file that has it, and when files define a value label of the same name differently, the
    first file's definition is kept. Files are appended Parquet files first, then in key order
    (a manifest's in its order).
- **A manifest.** `bucket [varlist], manifest(files.txt) [where(...)]` reads the files listed in
  a text file (`.dta`, `.parquet` and `.csv`): one line per file, its `s3://` path, then
  optionally a tab and its S3 version, then optionally a tab and its md5 (checked whenever a
  file is read whole). Lines starting with `#` are skipped. A file with a version needs no call
  to S3 when it is in the cache.
- **Describe.** `bucket describe using "s3://.../x.parquet"` shows a Parquet file's columns, their
  types, its number of rows and its size, from its footer alone, and returns `r(varlist)`,
  `r(N)` and `r(k)`. It loads nothing.
- **64-bit integers.** A 64-bit integer column with a value outside a Stata long would load as
  hexadecimal text; `bucket` loads it as a double, or as decimal text past 2^53, and names it.
- **Mistakes.** A varlist may use `*`, `?` and `a-b`; a name not found gets the closest names.
  A bad `where()` keeps DuckDB's suggestion, with a hint for Stata habits (`"text"`, `inlist()`,
  `td()`). Too little memory is rc 909, with what to do.

## The config file

A config file changes `bucket`'s defaults: `~/.config/bucket/config.yaml` (Windows:
`%APPDATA%\bucket\config.yaml`), or the file the global or environment variable
`BUCKET_CONFIG` names. It is flat YAML, like mintd's `config.yaml`; a missing file changes
nothing.

```yaml
# ~/.config/bucket/config.yaml
endpoint: https://s3.wasabisys.com
profile: wasabi
cache: /Volumes/data/bucket-cache
uv: /opt/tools/uv
```

| Key | Default |
|---|---|
| `endpoint` | mintd's endpoint when no profile is set either, else none (the profile's `endpoint_url`, else AWS S3) |
| `profile` | mintd's profile when no endpoint is set either, else none (AWS's default credentials) |
| `region` | none (the profile's, else AWS's) |
| `mintd_config` | `$MINTD_CONFIG_DIR/config.yaml`, else `~/.config/mintd/config.yaml` |
| `mintd_endpoint_key` | `storage_endpoint` |
| `mintd_profile` | `mintd` (used if the credentials file has it) |
| `cache` | `~/.cache/bucket` (Windows: `%LOCALAPPDATA%\bucket`) |
| `uv` | uv on `PATH`, else in `uv_dirs` |
| `uv_dirs` | `~/.local/bin:/opt/homebrew/bin:/usr/local/bin` (Windows: `~/.local/bin`; `;` between folders) |
| `aws_config_file` | `$AWS_CONFIG_FILE`, else `~/.aws/config` |
| `aws_credentials_file` | `$AWS_SHARED_CREDENTIALS_FILE`, else `~/.aws/credentials` |

- **Precedence:** an option (`endpoint()`, `profile()`, `region()`), then a Stata global named
  `BUCKET_` and the key in capitals (`global BUCKET_CACHE ...`), then the environment variable of
  that name (then, for three keys, `MINTD_CONFIG_DIR`, `AWS_CONFIG_FILE` and
  `AWS_SHARED_CREDENTIALS_FILE`), then the config file, then the default.
- An endpoint or a profile set anywhere turns mintd's defaults off for both, so mintd's keys
  never go to an endpoint you chose.
- A value may be quoted (taken as typed between the quotes); `#` after a space starts a comment;
  `~` is your home folder. An unknown key is a warning. A bad value, a key given twice, or a line
  that is not `key: value` is rc 198, naming the key (or line) and the file.
- The ado reads `uv` and `uv_dirs` itself, with a line parser, as it needs uv to run the
  Python part; `bucket_script` reads the rest, by the same rules.

`bucket settings uv` shows only the uv `bucket` runs, and where it came from, without running
Python, and returns them in `r(uv)` and `r(from)`. `mintd use` finds uv with it, so uv set once
here serves both.

`bucket settings` shows each setting's value and where it came from. It shows no secrets: no
keys or tokens, credentials files only by path, and an endpoint without any user, password or
query in its URL.

```stata
. bucket settings
config file: /Users/you/.config/bucket/config.yaml (default)

  setting               value                                 from
  endpoint              https://s3.wasabisys.com              config file
  profile               wasabi                                config file
  region                (none: the profile's, else AWS's)     default
  mintd_profile         mintd                                 default
  mintd_config          /Users/you/.config/mintd/config.yaml  default
  mintd_endpoint_key    storage_endpoint                      default
  cache                 /Volumes/data/bucket-cache            config file
  uv                    /opt/tools/uv                         config file
  uv_dirs               ~/.local/bin:/opt/homebrew/bin:...    default
  aws_config_file       /Users/you/.aws/config                default
  aws_credentials_file  /Users/you/.aws/credentials           default
```

## How it works

```
bucket.ado ──writes──▶ request file (URL, options, varlist, where(), run folder)
    │
    └─ shell: uv run --locked --script bucket_script <request> <result>
                  │  boto3: find the file, download it (or DuckDB: fetch part of a Parquet file)
                  ▼
       <c(tmpdir)>/bucket/<run>/<bucket>/<key>      and a result do-file of locals
       (with cache: <cache>/<id>/<bucket>/<key>, kept)
    │
bucket.ado ◀─ quietly include result; use / import parquet / import delimited; delete the run folder
```

- All S3 code is in `bucket_script`, a Python script with inline metadata. It has no `.py`
  suffix on purpose: `net install` would put a `.py` file in `PLUS/py/` and its lock file
  elsewhere, and uv only uses a lock that sits next to the script.
- A partial Parquet read goes through DuckDB, whose reads are boto3 ranged GETs pinned to the
  S3 version the lookup saw, so only the footer, the needed columns and the row groups that can
  match are fetched. Several files are read by one DuckDB query.
- Before Stata loads a Parquet file, one local pass counts its rows, estimates its size in
  Stata, and converts 64-bit integer columns that a long cannot hold.
- When several files include `.dta` or CSV files, the result lists the parts to load (the
  Parquet files joined into one, then each `.dta` and CSV file); the ado loads each (in a frame
  of its own, in Stata 16 or newer), saves it in the run folder, turns columns that are numbers
  in some parts and strings in others into strings, and appends them.
- Design and decisions: [DESIGN.md](DESIGN.md).

## Development

Files:

| File | What it is |
|---|---|
| `bucket.ado`, `bucket.sthlp` | the Stata command and its help |
| `bucket_script`, `bucket_script.lock` | the Python part, and its pinned dependencies |
| `bucket.pkg`, `stata.toc` | what `net install` installs |
| `pyproject.toml`, `uv.lock` | the dev venv for the tests (not used by the `bucket` command itself) |
| `tests/` | pytest, the Stata suites, and the Windows checklist |

Set up the dev venv once: `uv sync`.

**Tests**

| Command | What it covers | Needs |
|---|---|---|
| `uv run pytest` | `bucket_script` against a moto S3 server, including tests that count the bytes the server sends and the requests a cache hit makes | nothing else |
| `cd tests && stata-mp -b do run_all.do` | the installed package, through uv, against a local moto server; writes `run_all.log`, ends with `r(9)` on failure | Stata, uv |
| `cd tests && stata-mp -b do live.do` | PUBLIC files in a Wasabi bucket, which environment variables name; writes `live.log` | the `[mintd]` profile, and the `BUCKET_LIVE_*` environment variables in [tests/README.md](tests/README.md); a part whose variables are not set is skipped |
| `tests/WINDOWS.md` | a checklist for someone with Windows Stata | Windows |

`run_all.do` installs `bucket` into a scratch `PLUS`, never your own, gives the script
test-only AWS settings, never your `~/.aws`, a scratch `BUCKET_CACHE`, never your cache, and a
scratch `BUCKET_CONFIG`, never your config file. It starts moto through `shell` and stops it at
the end. `live.do` also points `BUCKET_CONFIG` at a scratch file.

**Rules**

- Live tests read PUBLIC products only. Never print data values from `labonly`, `licensed` or
  `private` products.
- Keep fixtures small (a few MB), delete what tests write, and never download a whole large
  product.
- After changing the dependencies in the header of `bucket_script`, run
  `uv lock --script bucket_script`. The ado runs uv with `--locked`, so a stale lock fails
  loudly (and `run_all.do` catches it).
- `mintd use` (in `../mintd-use`) relies on `bucket settings uv` (to find uv), the two call
  forms, `version()`, `md5()`, `cache` (for whole and partial reads), `bucket cache clear`,
  `BUCKET_CACHE`, `r(url)`, `r(size)`, `r(fetched)`, `r(version_id)`, `r(path)`, `r(cached)`,
  the `bucket: ` log line, and the four files landing in `PLUS/b/`; and, to read several files,
  `manifest()` and its format, `r(nfiles)`, `_source` and `generate()`. If you change any of
  these, update `../mintd-use/DESIGN.md` too.
- Bump the version in `bucket.ado`, `bucket.sthlp` and the `Distribution-Date` in `bucket.pkg`
  together.

## Status

Tested on StataNow 19.5 on macOS. Not yet tested: Windows (see `tests/WINDOWS.md`), Stata
14 to 18 (and so the path for Stata before 16, which preserves the data rather than using a
frame), and the `pq` fallback for Stata without `import parquet`.
