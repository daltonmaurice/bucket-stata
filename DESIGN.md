# Reading S3 data straight into Stata

Two layers, built in order:

1. **`bucket`** (this phase): a standalone Stata command that reads one file from any S3 or
   S3-compatible bucket (AWS, Wasabi, MinIO), or several files as one (phases 1d and 1e). It does not need mintd, but when mintd is set up
   and the user chooses no profile or endpoint, it uses mintd's (see "S3 access"). A config
   file can change its defaults (phase 1e). Phase 1f appends several files in a frame of their
   own, and adds `generate()` and `bucket settings uv`.
2. **`mintd use NAME`**: looks a product up in a data catalog, turns it into an `s3://` path
   plus endpoint, and hands it to `bucket`. It is a separate project, `../mintd-use`, which
   depends on `bucket`; `bucket` does not depend on it.

## Phase 1: `bucket`

### What the user types

```stata
bucket "s3://my-bucket/firms/firms.parquet", ///
    endpoint(https://s3.wasabisys.com) profile(wasabi) clear

bucket "s3://my-bucket/firms/monthly/", ///
    endpoint(https://s3.wasabisys.com) profile(wasabi)
```

```
bucket "s3://BUCKET/KEY" [, endpoint(URL) profile(NAME) region(NAME) clear]
```

### What it does

The flow adapts to what the path points at:

- **One object:** download it to a temp file and load it.
- **A folder** (the key ends in `/`, or no object has exactly that key but objects sit under
  `KEY/`):
  - one file under it: load that file;
  - several: download nothing, print each file with its size as a clickable link that re-runs
    `bucket` on that file with the same options, then the files' total size and how to read part
    of the largest Parquet file, and exit with rc 198. (With a varlist, `where()` or `allfiles`,
    its Parquet files are read as one instead: phase 1d.) A file whose path holds
    `"`, `` ` ``, `$`, `\`, a brace or a control character is listed as plain text, with no
    link: in the link it would end the link or its quotes, or make Stata expand a macro, so a
    key could add a link of its own that runs any command;
  - none: rc 601.
- **Nothing there:** rc 601.

Loading, by extension:
- `.dta`: `use`
- `.parquet`: `import parquet` when available (StataNow); otherwise `pq use` if installed;
  otherwise an error suggesting `ssc install pq`
- `.csv`: `import delimited`
- anything else: an error naming the supported types

Other behaviour:
- `clear` works as in `use`: data in memory that has changed and no `clear` gives rc 4, checked
  before anything else, so offline too (phase 1d).
- **The temp file's path mirrors where it came from:**
  `<c(tmpdir)>/bucket-<run id>/<bucket>/<key>`, keeping the original file name. For example,
  `.../bucket-St4821.000002/my-bucket/firms/firms.dta`.
  - Error messages then show where the data came from, and so do `c(filename)` and `describe`
    after a `.dta` load (`import parquet` and `import delimited` do not set `c(filename)`).
  - The per-run folder keeps two Stata sessions reading the same file from colliding.
  - Filtered Parquet results use the same path.
  - `` ` `` and `$` in the bucket or key become `_` in the path: Stata expands a macro reference
    a file name holds, even inside its own loaders (`import delimited` is an ado-file), and
    `` `=...' `` would run code. So does `"`, which ends a quoted name (and with `'` after it,
    compound quotes). On Windows, so do the characters it forbids.
  - On Windows, keep the path under the 260-character limit by shortening the middle of long
    keys while keeping the file name. The limit leaves room for the 9 characters boto3 adds to
    the name of the file it writes while it downloads (`.xxxxxxxx`, beside the path).
- The whole run folder is deleted when the command ends, whether it succeeded or failed.
- **A temp folder other users can write to** (`c(tmpdir)` is `/tmp` on Linux; macOS and Windows
  give each user their own). Stata names temp files `St<pid>.<n>`, which others can guess, and
  `tempfile` names a file without making it. So:
  - The ado makes the result and stderr files itself, empty, before it runs the script: Mata's
    `fopen()` with `"w"` makes only a new file, so a file someone else made first under that
    name is an error, not a result to run. The script writes into those files (not to a second
    name renamed over them), and the ado runs the result only if it ends with the script's
    last line, `* the end of bucket_script's result`.
  - The run folder sits in the temp folder itself, as `bucket-<run id>`: a folder of bucket's
    there would belong to whoever made it first, could not hold other users' run folders, and
    its owner could rename theirs. In `/tmp` (sticky) no one else can rename or delete it.
  - Stata makes folders readable by everyone (`mkdir`'s `public` makes no difference), so the
    script makes the run folder private (0700) before it writes anything in it: it holds the
    files read, which can be licensed data.
- After a load, it prints one line for the log and returns it in `r()`:
  `bucket: s3://bucket/key (1.2 MB, S3 version 3HL4kqtJ...)`. The returned values are `r(url)`,
  `r(size)`, `r(fetched)` and `r(version_id)`. `r(version_id)` is empty when the bucket has no
  versioning; `r(fetched)` equals `r(size)` for a whole file.
- **Failures** (no credentials, access denied, bucket not found, endpoint unreachable): a
  readable one-line message and a nonzero rc. No Python traceback.

### How it works

- **uv runs the Python, not Stata.** All S3 code is in `bucket_script`, a self-contained Python script with no `.py` suffix.
  - Its header declares the Python version and packages (inline script metadata).
  - The versions are pinned in a lock file made with `uv lock --script`.
  - Nobody runs `python set exec` or pip. On first use, uv fetches a suitable Python and the
    packages, then reuses them.
  - This does not depend on Stata's Python integration at all.
- **How the ado calls it:**
  1. It writes a small request file (URL, options, varlist, `where()`, the run folder, whether
     a Parquet reader is installed) as a single UTF-8 JSON object, escaping `"`, `\` and all
     control characters (`\x00`–`\x1f`, `\x7f`) so embedded newlines or quotes can never smuggle
     request keys (`bucket_script` validates a JSON object of strings, keeping `\n`-only
     `name=value` parsing as a legacy fallback).
  2. It locates `bucket_script` along `c(adopath)`, skipping the current working directory
     (`.`) unless global `BUCKET_DEV` is non-empty so an untrusted working directory cannot
     hijack it. It builds the `uv run --locked --script bucket_script <request file> <result file>`
     command in Mata (POSIX single-quoting on Unix; strict `cmd.exe` quoting and validation on
     Windows) and runs it with `quietly shell \`macval(cmd)'`. The request file means `where()`
     quotes never pass through shell quoting.
  3. The script writes the result as a small do-file that sets locals (rc, message, size,
     version, listing). The ado runs it with `include`. Every character Stata would read as a
     quote, a macro or an escape, and every control character, is written as `char()`: the
     values carry S3 keys, and a CR or LF in one would end its line and run the rest as a
     command. The ado then uses the values that hold a key or version with `macval()`, so a
     macro reference in one is not expanded. So does every value it is given: the path, the
     varlist and the options (phase 1d).
  4. Stata's `shell` does not return the exit code, so a missing result file is itself an error.
     The ado shows the captured stderr in that case.
- **Finding uv:** `BUCKET_UV` if set, as a Stata global (e.g. in `profile.do`) or an environment
  variable; else `uv` on PATH; else the default install folders (`~/.local/bin/uv`,
  `/opt/homebrew/bin/uv` and `/usr/local/bin/uv`, and `%USERPROFILE%\.local\bin\uv.exe` on
  Windows), skipping empty and `.` entries in `PATH` and `uv_dirs`. The fallback matters because Stata launched from the macOS Dock does not get the
  shell's PATH (nor shell environment variables, hence the global). If uv is not found, the
  error says how to install it. (Phase 1e adds `uv` in the config file, after `BUCKET_UV`, and
  makes the default folders the config file's `uv_dirs`.)
- **First run:** the ado prints a one-line notice, so a slow first call doesn't look like a
  hang, until uv has run `bucket_script` with this lock file once (phase 1d).
- **Windows** is a target. `shell` behaves differently there (a console window opens, `cmd.exe`
  quoting, backslash paths), so the code branches on `c(os)` where needed. Packaging must make
  sure the script and its lock file sit together after `net install`. A `.py` file would go to
  `PLUS/py/` and the lock file elsewhere, so the script ships as `bucket_script` with
  `bucket_script.lock`, and all four package files land in `PLUS/b/` (by first letter).
- **S3 access:** boto3 and its standard credential chain: environment variables,
  `~/.aws/credentials` and `~/.aws/config` profiles, SSO (after `aws sso login`), instance roles.
  - `profile()` picks a profile, `endpoint()` sets an S3-compatible endpoint, `region()` sets the
    region.
  - The help file should say that `endpoint_url` can be set once in a `~/.aws/config` profile
    instead of typing `endpoint()` every time (check that boto3 honours it).
  - **mintd's settings by default:** with no `profile()`, no `endpoint()`, and none of
    `AWS_PROFILE`, `AWS_DEFAULT_PROFILE`, `AWS_ACCESS_KEY_ID`, `AWS_ENDPOINT_URL(_S3)` set, the
    script uses mintd's settings if mintd is set up, resolved as mintd resolves them: the
    endpoint is `storage_endpoint` in `$MINTD_CONFIG_DIR/config.yaml`, else
    `~/.config/mintd/config.yaml`; the profile is `mintd` if that config supplies a valid
    endpoint and the AWS credentials file has a `[mintd]` section (without a valid endpoint,
    mintd's profile is never returned). Any explicit choice turns the defaults off entirely, so mintd's keys
    are never paired with an endpoint the user typed. (SigV4 never sends the secret key, and
    signatures are bound to the host, so even that pairing would leak only the key ID; it is
    avoided anyway.) A config that is not valid YAML is a one-line error, rc 198. (Phase 1e:
    mintd's config, its endpoint key and the profile name can each be set in bucket's config
    file, and an endpoint or profile set there is a choice too.)
  - A profile that is not found is rc 672, as are missing credentials. Both messages name the
    files boto3 read: those `AWS_CONFIG_FILE` and `AWS_SHARED_CREDENTIALS_FILE` choose, else
    `~/.aws/config` and `~/.aws/credentials`.
- **Missing uv, or uv cannot set up the environment** (e.g. offline on first run): a one-line
  error saying what to do, rc 199. A `BUCKET_UV` that does not exist is rc 199 too, and one that
  runs but prints nothing gets a message of its own rather than "uv's messages are above".

### Testing

- **Python:** pytest with moto (mock S3), in a uv-managed `.venv` in this folder (`pyproject.toml`
  with dev dependencies).
- **Stata, offline:** batch Stata (`stata-mp -b do`) against a local moto server, using
  `endpoint(http://127.0.0.1:PORT)`.
- Stata tests run `bucket` exactly as users will, through `uv run --script`, with no
  `python set exec`.
- **Windows:** not testable on this Mac. Keep a short checklist in `tests/WINDOWS.md` for someone
  with Windows Stata to run (`run_all.do`, plus a check that a path with spaces works).
- **Stata, live:** public files in a bucket on `https://s3.wasabisys.com`, read with the AWS
  profile mintd uses (`mintd config show` names it), for example a folder of 3 small Parquet
  files and one of 24 small `.dta` files. `live.do` takes every path from an environment
  variable, so the repository names no bucket or file (`tests/README.md`).
- **Data rule:** live tests read PUBLIC products only. Never print data values from objects under
  `labonly`, `licensed` or `private` products.

## Phase 1b: fetch only part of a Parquet file

### What the user types

```stata
bucket id state zip using "s3://my-bucket/firms/yearly/firms_2024.parquet", ///
    where("state = 'CT'") endpoint(https://s3.wasabisys.com) profile(mintd) clear
```

```
bucket "s3://BUCKET/KEY" [, OPTIONS]                                   (unchanged)
bucket [varlist] using "s3://BUCKET/KEY" [, where("CONDITION") OPTIONS]
```

### What it does

- **Parquet:** download only what is needed:
  - the file's footer (its index);
  - the columns in `varlist`;
  - the row groups whose statistics show they can contain rows that match `where()`.
  Rows that don't match are then dropped before the data reaches Stata.
- **`where()`** is a SQL-style condition, as in the pq and parqit packages. For example,
  `state = 'CT' and year >= 2020`. It is not Stata's `if`. The help file must say that SQL
  missing-value (NULL) rules apply, not Stata's.
- **`.dta`:**
  - `varlist` is resolved in Mata against `describe using ..., varlist` (supporting wildcards
    and ranges while blocking `if`/`in`/`using` clause injection and macro expansion) and the
    validated column names are passed to `use varlist using`, which saves memory but not download
    time;
  - `where()` is an error.
- **CSV:** `varlist` and `where()` are both errors that say why.
- **Folders:** several files are listed rather than combined. (Phase 1d reads a folder's
  Parquet files as one.)
- **Version pinning:** reads the exact S3 version the lookup saw, as downloads do now. In a
  bucket without versions, every read carries the ETag the lookup saw (If-Match), so a file
  replaced mid-read is an error rather than a mix of two files.
- **Getting the result into Stata:** the selected rows and columns are written to a small temp
  Parquet file and loaded with the same Parquet loader as today. This keeps Stata's own type
  mapping. The temp file is deleted afterwards.
  - StataNow's `import parquet` fails on a file with no rows (`r(3900)`). So when nothing
    matches, the script writes one row of missing values and the ado drops it, which leaves an
    empty dataset with the columns typed as a full load would type them. (Since phase 1d, this
    is done in one pass with the other fixes a Parquet file gets before Stata loads it.)
- **The log line** also reports how much was fetched, e.g.
  `bucket: s3://... (877.0 MB file, fetched 41.3 MB, 3 of 41 columns, S3 version ...)`.
- **Failures:**
  - a bad `where()` gives rc 198 with the engine's message in one line (and, since phase 1d,
    its suggestion of a name, and hints for Stata habits);
  - an unknown column gives rc 111 (since phase 1d, with the closest names);
  - no matching rows gives an empty dataset that still has the columns, not an error.
- **Engine:** DuckDB reads the file through a small fsspec file system whose every read is a
  boto3 ranged GET pinned to the version (or ETag). DuckDB does the column selection, the
  row-group pruning, the SQL `where()` and the temp Parquet file; the reads are counted for the
  log line. Each DuckDB connection is locked down (`autoinstall_known_extensions`,
  `autoload_known_extensions`, `allow_community_extensions`, `allow_unsigned_extensions`, and
  `enable_external_access` disabled; `allowed_paths` scoped to the output file and
  `allowed_directories` to `bucket://` plus the scratch folder; `lock_configuration = true`), so
  `where()` cannot install extensions, read local files, or make network requests. duckdb and
  fsspec go in the script header and lock file with boto3, so users install nothing by hand.
  - Rejected: s3fs (aiobotocore pins botocore, a 50 MB read-ahead over-fetches, and it still
    needs DuckDB for SQL); DuckDB's httpfs on a presigned URL (works, but the extension downloads
    at run time outside the lock, bytes fetched are only in DuckDB's logs, and the presigned URL
    is a credential that shows up in error messages); pyarrow with DuckDB on top (DuckDB alone
    already does everything pyarrow would).

### How to check it works

- A test must count the bytes actually fetched and show that a column subset of a large fixture
  fetches far less than the file size.
- A test must show version pinning holds: overwrite the object between lookup and read, and the
  old version is still the one read.
- Live filtered reads use a small public Parquet file. (Phase 1d adds a
  live read of part of a folder of large files, which `live.do` is given; never a whole one.)
- **Disk:** tests keep downloads small, delete what they write, and never download a whole large
  product.

## Phase 1c: a pinned version, an md5 check and a cache

### What the user types

```stata
bucket "s3://my-bucket/firms/firms.dta", ///
    version(001794322702037728778-huLnpezVIV) md5(9e107d9d372bb6826bd81d3542a419d6) cache clear

bucket cache clear
```

```
bucket "s3://BUCKET/KEY" [, version(ID) md5(HASH) cache OPTIONS]
bucket [varlist] using "s3://BUCKET/KEY" [, where("CONDITION") version(ID) cache OPTIONS]
bucket cache clear
```

### What it does

- **`version(ID)`** reads that S3 version (`VersionId`) instead of the latest, for a whole file
  or part of a Parquet file. The path must be one file, not a folder (rc 198, for either form
  of folder). A version that is not there is rc 601, `file s3://... not found at S3 version ID`:
  S3 answers 404 for an unknown version, 400 in a bucket without versions, and 405 for a delete
  marker. A HEAD's error has no body, so its 400 says only "400", which expired credentials also
  give; after a 400, a GET of that version says which it is. The server must also say it sent
  that version: one that answers with another version, or none (a store that ignores versions),
  is rc 601 too, so its object is never read, cached or reported as that version.
- **`md5(HASH)`** checks the whole file after it downloads, and every time it is read from the
  cache. On a mismatch, the file is deleted, nothing is cached, the data in memory are left alone,
  and the rc is 639 (Stata's "checksums do not match"). It needs a whole file, so with a varlist
  or `where()` on a Parquet file it is rc 198. For a single-part upload, the ETag is the md5.
- **`cache`** keeps whole files, one for each bucket, key and S3 version, and reads a cached
  version with no download.
  - With `version()`, a cached file is read with no call to S3 at all. Without it, one HEAD asks
    which version is the latest, then that version comes from the cache if it is there.
  - Only a known version is cached: never from a bucket without versions, nor the `null`
    version (which a bucket with versioning suspended can overwrite).
  - Part of a file (a varlist or `where()`) was never cached here; phase 1d caches it, by
    version, varlist and `where()`.
  - The log line ends `, from the cache)` on a hit. `r(cached)` is 1 then, else 0; `r(fetched)`
    is 0 on a hit.
  - `r(path)` is the local file loaded: the cached file, or else the run folder's temp file,
    already deleted by the time `bucket` returns.
- **The cache folder:** `BUCKET_CACHE` as a Stata global or environment variable (the ado
  passes it on, as with `BUCKET_UV`); else `~/.cache/bucket`; on Windows
  `%LOCALAPPDATA%\bucket`, the usual place for a program's cache there (uv and pip use it too).
  (Phase 1e: or `cache` in the config file.)
- **`bucket cache clear`** deletes what `bucket` put in the cache folder and nothing else, and
  prints how many files and bytes went. A subcommand, as in `estimates clear` or `macro drop`,
  because it reads no file.

### How it works

- **Layout:** `<cache>/<id>/<bucket>/<key>`, where `<id>` is the first 32 hex digits of the
  SHA-256 of the normalized endpoint, bucket, key and version, and `<bucket>/<key>` is laid out
  by the same function as the run folder (`mirror_path`). So:
  - `c(filename)` still names the source;
  - each version has a folder of its own, even where `mirror_path` changes a key to make it safe
    (`..`, characters Windows forbids, shortening), which can make two keys look the same;
  - one file per folder, so a key that is another key's folder (`a` and `a/b`) cannot clash;
  - no path traversal: the key only ever names things inside `<id>/<bucket>/`;
  - on Windows the path is kept 24 characters under MAX_PATH, the room the temp file beside it
    needs (mkstemp's `~XXXXXXXX.part`, plus the 9 characters boto3 adds while it writes);
  - each `<id>` folder holds a marker file, `.bucket-cache`, that says `bucket` made it.
- **Atomic writes:** the download goes to a temp file made by `mkstemp` in the cached file's own
  folder. It is checked against `md5()` if given, made read-only, and only then renamed into
  place with `os.replace`. A lookup only ever checks the final name, so a crash leaves at most a
  temp file, which is never served. Two sessions caching the same version both rename a whole
  file into place. Windows will not replace a read-only file, so if the rename fails and the file
  is already there, the session that lost keeps the one that is there.
- **Read-only cached files:** a `.dta` loaded from the cache becomes `c(filename)`, and a plain
  `save, replace` would otherwise write the user's edits into the cache, to be served later as
  that S3 version. Stata refuses (rc 608) to overwrite a read-only file.
- **Private:** cached files can be licensed data, and they stay until the cache is cleared,
  unlike the run folder, which is deleted after each run. So the cache folder (when `bucket`
  makes it) and each `<id>` folder are made readable by the user only (0700), and cached files
  0400. A cache folder that was already there, chosen with `BUCKET_CACHE`, keeps its mode.
- **Clearing** deletes only the folders whose names are cache ids (32 hex digits) and that hold
  the marker, so pointing `BUCKET_CACHE` at a folder that holds other things, even folders named
  by md5s or UUIDs, does not lose them. It removes the read-only flag first, which Windows needs
  before it deletes a file.
- **Keyed by normalized endpoint, bucket, key and version.** Scoping the cache ID to the
  normalized endpoint (redacted, lowercased scheme and host, no trailing `/`, resolved without
  S3 calls from `endpoint()`, `AWS_ENDPOINT_URL(_S3)`, or the profile's `endpoint_url`,
  defaulting to `https://s3.amazonaws.com`) prevents cross-endpoint cache poisoning between
  S3-compatible stores while still hitting the cache when the same endpoint is reached via
  `endpoint()` or the profile's `endpoint_url`. A store that ignores versions cannot fill the
  cache, since the server must confirm the version (see `version()`); `md5()` is the check on
  the content itself. Cache directories and markers are verified to be real user-owned
  directories/files (no symlinks) on POSIX before reads and writes.

### How to check it works

- pytest, against moto: `version()` on a versioned bucket; a missing version, a bucket without
  versions and a delete marker (601); a server that answers with another version, or none (601,
  nothing cached); a 400 that is really expired credentials (672); an md5 mismatch (639; the
  file deleted, nothing cached); a
  cache hit making no GET (and with `version()`, no request at all, counted by the test server);
  a dropped download that leaves nothing in the cache, and a leftover temp file that is never
  served; two sessions caching one file at once; filtered and unversioned reads bypassing the
  cache; clearing that leaves other files alone, even a folder named like a cache id; the cache's
  folder and file modes; the Windows path limit with room for the temp file, in the cache and in
  the run folder; a result do-file with one line per local whatever the values hold; listings
  that give no link to a name that would break it.
- `run_all.do`: the same through Stata, with `r(path)` and `r(cached)`, a cache hit with
  `version()` making no S3 call (same endpoint, unknown profile) while a different endpoint
  misses, and `save, replace` refused. It sets `BUCKET_CACHE` to its scratch folder, never the
  user's cache. Also keys holding CRs, loaded and listed, that must not run a command, and a
  click on the link of an odd but safe name.
- `live.do`: a public `.dta` file with `version()` and `md5()` (its ETag),
  read twice with `cache` (the second read from the cache), then `bucket cache clear`. It uses a
  scratch `BUCKET_CACHE` too.

## Phase 1d: what research assistants ran into

Simulated research assistants used `bucket` (directly and through `mintd use`) on large data
products. These are the problems they hit, and what `bucket` does now.

### What the user types

```stata
bucket id type name zip using "s3://my-bucket/firms/yearly/", ///
    where("state = 'CT'") clear
bucket describe using "s3://my-bucket/firms/yearly/firms_2007.parquet"
```

```
bucket [varlist] using "s3://BUCKET/FOLDER/" [, where("CONDITION") OPTIONS]   several Parquet files
bucket "s3://BUCKET/FOLDER/", allfiles [OPTIONS]                              ... all of them, whole
bucket [varlist], manifest(FILENAME) [where("CONDITION") cache OPTIONS]        a list of files
bucket describe using "s3://BUCKET/KEY" [, version(ID) endpoint(URL) profile(NAME) region(NAME)]
```

### What it does

1. **64-bit integers.** Stata's `import parquet` loads a 64-bit integer column (INT64 or
   UINT64) that holds any value outside a long (-2,147,483,647 to 2,147,483,620) as hexadecimal
   text: 3000000000 becomes `b2d05e00`, and 1 stays `1`. `bucket` converts such a column to a
   double when every value is within ±2^53, which a double holds exactly, and to decimal text
   otherwise, and prints one line naming the columns it converted. This holds for whole files,
   part of a file and several files.
2. **Several Parquet files as one.** A varlist or `where()` on a folder, or `allfiles`, reads
   every Parquet file under it (subfolders too) as one dataset, in one query, and adds a column
   `_source` holding each row's S3 key. Columns are matched by name (DuckDB's `union_by_name`);
   a column missing from a file is missing for its rows. Before the load, one line for each
   column read (or named in `where()`) whose type differs between the files, giving the type it
   is read as, and one for each that some files lack. Files that are not Parquet are left out,
   with a line saying so (since phase 1e, `.dta` and CSV files are read too); so are Parquet
   files with no columns, which DuckDB cannot read. Each
   file is pinned to the S3 version its lookup saw, as a single file is. `md5()` and `version()`
   are for one file, so with a folder they are rc 198. Returns `r(nfiles)`; `r(url)` is the
   folder, `r(version_id)` is empty, and `r(size)` and `r(fetched)` are totals. A column
   `_source` in the files already is rc 110.
3. **A manifest.** `manifest(FILENAME)` lists the files to read, so that `mintd use` can read a
   folder that a DVC output holds, each file at the version DVC recorded:
   - a UTF-8 text file, one line per file: its `s3://` path, then optionally a tab and its S3
     version, then optionally a tab and its md5;
   - blank lines, and lines starting with `#`, are skipped; a line may end in CRLF;
   - a version pins that file (with `cache`, a cached file at that version needs no call to S3);
     an empty one reads the latest;
   - an md5 is checked when the files are read whole (no varlist or `where()`), as `md5()` checks
     one file; with a varlist or `where()` only part of each file is fetched, so it is not
     checked, and the version is what pins the file;
   - every file must be a `.parquet` file (rc 198; since phase 1e, a `.dta`, `.parquet` or
     `.csv` file); a manifest that is not there is rc 601;
   - a relative path is the working folder's; `version()` and `md5()` options are rc 198 with it.
   `r(url)` is empty after a manifest read.
4. **`bucket describe`.** A Parquet file's columns, their types in the file and in Stata, its
   rows, columns and row groups, from its footer alone: nothing else is fetched or loaded, and
   the data in memory are left alone (no `clear` needed). Returns `r(varlist)`, `r(N)`, `r(k)`,
   `r(size)`, `r(fetched)`, `r(url)` and `r(version_id)`. A folder is listed, each file a link
   that describes it. A 64-bit integer column shows the type it will load as, from the footer's
   statistics. The help and README examples now use columns their files have.
5. **The cache, for part of a file.** With `cache`, part of a Parquet file is cached too, keyed
   by bucket, key, S3 version, the varlist (each name once, in order, as typed: a fixed version's
   columns expand the same way every time) and `where()` (less its quotes), and only when the
   version is known. With `version()`, a cached part needs no call to S3. The same goes for
   several files: every file's version must be known. A `.dta` read with a varlist downloads the
   whole file, so `cache` keeps that file.
6. **Memory.** Before Stata loads anything, one line says how many rows and columns, and about
   how much memory they take in Stata: `(loading 7,280,346 rows of 5 columns, about 939.2 MB in
   Stata)`. For a `.dta` file that comes from its header. When `import parquet` runs out of
   memory it gives rc 3598, which `bucket` turns into rc 909 (what `use` gives), with a line
   saying to read fewer columns or rows, or raise `max_memory`.
7. **`where()` and varlist errors.** DuckDB's suggestion ("Candidate bindings: ...", "Did you
   mean ...?") stays in the one-line error. Hints for Stata habits are printed above it: text in
   double quotes (SQL wants single quotes; double quotes name a column), `inlist()` (SQL's
   `IN (...)`), `td()` (SQL's `DATE 'YYYY-MM-DD'`), and a bare word that is no column's name. A
   varlist may hold Stata's wildcards (`*`, `?`) and ranges (`a-b`, in the file's order); a name
   not found is rc 111 with the closest column names.
8. **Changed data first.** Changed data in memory and no `clear` is rc 4 before any call to S3,
   so offline too.
9. **Consistent return codes.** A `BUCKET_UV` that does not exist is rc 199, like a missing uv;
   an AWS profile not found is rc 672, like missing credentials, and both name the files
   `AWS_CONFIG_FILE` and `AWS_SHARED_CREDENTIALS_FILE` choose.
10. **The request file** splits on `\n` alone, not `str.splitlines()`, which also ends a line at
    U+2028, U+0085, `\x1c` and others, cutting a value short.
11. **Any S3 key.** The ado expanded the path it was given as a macro (``local url `"`using'"'``),
    so a key holding `` ` ``, `$`, `"` or `\` was expanded or broke. It now uses every value it
    is given with `macval()`, so a key passed in compound quotes (as `mintd use` passes one) is
    read exactly. A local file's name has `_` for `\` as well as for `` ` `` and `$`: Stata reads
    `\` as a folder separator on every system, and could not delete such a file.
    `macval()` stops expansion, not quoting: a key holding `"'` ends the compound quotes around
    it, so a key from S3 is never put in a Stata expression. Where the ado tests one (whether a
    part of a folder read has a key, for `_source`), Mata does (security review, 2026-12-02:
    until then, a key such as ``x"' != "" | filewrite(...) > 0 | `"y.csv`` in a folder read as
    one ran its `filewrite()`). For the same reason a local file's name has `_` for `"` too.
12. **The first-run note** shows only until uv has run `bucket_script` with this lock file once.
    The ado then writes a marker, `<c(tmpdir)>/bucket-uv-ready-<hash>`, named by Mata's `hash1()`
    of the lock file plus username and home directory (so users sharing `/tmp` do not collide),
    and a new lock (a new release) shows the note again.
13. **Folder listings** end with the files' total size, and an example of reading part of the
    largest Parquet file with a varlist and `where()`. When uv runs but prints nothing (a
    `BUCKET_UV` that is not uv), the error says that, not "uv's messages are above".

### How it works

- **Each file of a folder is pinned by a HEAD**, eight at a time, after a ListObjectsV2 listing.
  ListObjectVersions would give versions in the listing, but keys may lack the right to call it
  (Wasabi answers AccessDenied).
- **One file system for DuckDB.** Every file DuckDB reads goes through one fsspec file system as
  `bucket://<i>.parquet`: an S3 object in ranged GETs pinned to its version (or ETag), counted;
  or a local file. DuckDB would read a local path holding `[`, `*` or `?` as a pattern.
- **`_source`** comes from DuckDB's `filename` column (under a name no file uses), whose index is
  mapped to the file's key.
- **One pass before every Parquet load** (`finalize`): one query on the local file counts its
  rows, takes each 64-bit column's minimum and maximum and each string column's longest value.
  From those come the conversions and the memory estimate (Stata stores a string as long as its
  longest value, or as a strL past 2,045 bytes). Only when a column needs converting, or there
  are no rows, is a new file written, in the run folder; otherwise Stata loads the file as it
  is. The pass took 0.13 s on a 2-million-row file.
- **Whole files of a folder or manifest** are downloaded (into the cache with `cache`, each by
  bucket, key and version, as a single file is; each checked against its md5), then joined
  locally by the same query.
- **A cached part** sits at `<cache>/<id>/<bucket>/<key>`, where the id hashes the normalized
  endpoint, the files' buckets, keys and versions, the varlist and `where()`. Beside it, in the
  id folder, `.bucket-part` keeps what the log line needs on a hit (the files' size, their number
  of columns, the notes on them); it is written atomically via a private (`0600`) temp file
  before the cached file is renamed into place, and validated on read. `bucket cache clear`
  deletes it with its folder, and does not count it. (Phase 1f: for several files, the id hashes
  the source variable's name too.)
- **What it does not change:** DuckDB's choice of a common type. A column that is DOUBLE in some
  files and VARCHAR in others is read as VARCHAR, so 1.0 becomes `"1.0"` beside `"1"`; the note
  says so. A file whose column names differ only in case (`id` and `ID`) has the second renamed
  by DuckDB (`ID_1`) in a filtered or combined read, as before. `import parquet` loads a DECIMAL
  column as text; that is left as it is.
- **Time is bound by the bytes.** The RAs' read of 7 columns of a folder of 18 large Parquet
  files (8.5 GB in all), for one state, fetches 1.8 GB however it is done (that state's rows are in every row group).
  Their loop of 18 reads took 259 s. One query, with up to about 50 GETs at once, took 100 to
  163 s, at 11 to 18 MB/s, which is what parallel GETs reach from the test computer.

### How to check it works

- pytest: 64-bit columns converted (to double, to text, and left alone), in whole and partial
  reads; the memory estimate, and a `.dta` header's rows and columns; a folder read with a type
  that differs, a column that is missing, a file that is not Parquet and one with no columns;
  pinning (a file overwritten after its lookup is read at the version seen); `allfiles`, cached
  file by file; manifests (parsing, rejects, versions, md5s, a cached manifest needing no S3);
  describe fetching only the end of the file; the part cache (a hit makes one HEAD, or with
  `version()` none; another varlist or `where()` misses); `where()` errors with DuckDB's
  suggestion and the hints; varlist wildcards, ranges and close names; request values holding
  U+2028 and the like.
- `run_all.do`: the same through Stata, plus rc 4 with an endpoint that cannot be reached, rc 909
  under `set max_memory 32m`, the first-run marker, a silent `BUCKET_UV`, and keys holding `"`,
  `\`, `$`, `` ` `` and U+2028 passed in compound quotes, which load, return `r(url)` exactly, run
  nothing and leave no run folder behind.
- `live.do`: a small Parquet file read whole and in part, described, and its part cached; a
  folder of a few small Parquet files read whole, in part and through a manifest; a folder of
  large files, only ever described or read in part. Every path, varlist and `where()` comes
  from an environment variable (or a global), so `live.do` names no bucket or file; a part whose
  variables are not set is skipped, with a line naming them (`tests/README.md`).

## Phase 1e: `.dta` and CSV files among several, and a config file

Product folders often hold `.dta` files, which phase 1d left out of a folder read. And
`bucket`'s defaults (mintd's profile name and config, the cache folder, where uv is) were fixed
in the code.

### What the user types

```stata
bucket employees year using "s3://my-bucket/firms/monthly/", clear
bucket "s3://my-bucket/firms/monthly/", allfiles cache clear
bucket, manifest(files.txt) clear          // lines for .dta, .parquet and .csv files
bucket settings
```

```
bucket settings [, endpoint(URL) profile(NAME) region(NAME)]
```

```yaml
# ~/.config/bucket/config.yaml (Windows: %APPDATA%\bucket\config.yaml), or $BUCKET_CONFIG
endpoint: https://s3.wasabisys.com
profile: wasabi
cache: /Volumes/data/bucket-cache
```

### What it does

1. **Folder reads and manifests take `.dta`, `.parquet` and `.csv` files**, mixed. A folder's
   other files are left out with a line saying so; a manifest that lists another type is rc 198.
   - Parquet files: as before, one DuckDB query that fetches only what it needs.
   - `.dta` and CSV files: each is downloaded whole, pinned to the S3 version its lookup saw,
     checked against its md5 when the manifest gives one, and cached with `cache` (with a
     version, a cached file needs no call to S3). Stata loads each on its own, with the varlist
     (`use varlist using` for a `.dta` file; `import delimited`, then `keep`, for a CSV file),
     gives it `_source` (its S3 key), and appends them all, the Parquet files first.
   - A name in the varlist selects what it can in each file (wildcards and ranges as in Stata);
     a file without it has it missing. A name that selects nothing in any file is rc 111, with
     the names that differ from it only in case.
   - **`where()` is SQL, for Parquet files.** With any `.dta` or CSV file among those read it is
     rc 198, naming them (the first three and how many more), and saying to give a varlist and
     use `keep if` after loading. `bucket` does not translate SQL to Stata.
   - **Type conflicts.** A column that is numeric in some files and a string in others is read
     as a string in all; never `append, force`, which would drop the values. Each number becomes
     the shortest text that reads back as the same number (as a float, for a float column):
     `1234567890123`, `.1`. `.` becomes `""`; `.a` to `.z` stay. One line per column, worded as
     the Parquet notes are: `column x is numeric in 3 files and string in 1 file (b.dta): read
     as a string, the numbers as text`. So is the line for a column some files lack.
   - **Labels** follow `append`: a variable keeps the variable label, format and value label of
     the first file that has it; when two files define a value label of the same name, the first
     definition is kept whole. A column read as a string loses its value label. The help says so.
   - **Unchanged:** the line before the load, now `(loading 697,955 rows from 24 files, at most
     41.8 MB in Stata)` (rows from the `.dta` headers and the CSV files' lines, memory from the
     file sizes: the columns are not known until Stata loads them); the 64-bit conversion of the
     Parquet files; `r(nfiles)`, `r(size)`, `r(fetched)` (the bytes fetched, Parquet and whole
     files) and `r(cached)` (1 when nothing was fetched). `r(path)` is empty, as there is no one
     file. The log line counts the files by type: `(1 Parquet file, 2 .dta files and 1 CSV
     file, 4.8 KB, fetched 4.8 KB)`.
   - A failure while Stata loads the parts (a name no file has, a `_source` column, a corrupt
     file, memory) leaves the data in memory as they were.
2. **A config file** changes each default. Keys: `endpoint`, `profile`, `region`,
   `mintd_config`, `mintd_endpoint_key`, `mintd_profile`, `cache`, `uv`, `uv_dirs`,
   `aws_config_file`, `aws_credentials_file`.
   - **Precedence:** an option (`endpoint()`, `profile()`, `region()`), a Stata global
     `BUCKET_<KEY>`, the environment variable `BUCKET_<KEY>` (then `MINTD_CONFIG_DIR`,
     `AWS_CONFIG_FILE` or `AWS_SHARED_CREDENTIALS_FILE` for their keys), the config file, the
     default. The defaults are those of phases 1 to 1d.
   - **mintd's settings** still pair: an endpoint or a profile set anywhere turns both off, so
     mintd's keys only go to mintd's endpoint.
   - **The file:** flat YAML, `key: value` lines as in mintd's config. A missing file means the
     defaults, silently. An unknown key prints a warning (above whatever the command prints) and
     is ignored. A bad value (an endpoint that is not a URL, a region with a space, an empty
     value, a uv that does not exist), a key given twice, or a line that is not `key: value` is
     an error naming the key, or the line, and the file: rc 198, or rc 199 for uv, as for
     `BUCKET_UV`.
3. **`bucket settings`** prints each setting's value and where it came from: option, global,
   environment variable, config file, or default (for the endpoint and profile, mintd's config
   or profile, or why they are not used). It never prints a secret: no keys or tokens, the
   credentials files by path only, and an endpoint without any user, password or query in its
   URL. It loads nothing, so it needs no `clear`.

### How it works

- **The result lists the parts** to load: `s3nparts`, and for each part its type, local file,
  S3 key (empty for the Parquet part, which has `_source` already), whether its one row stands
  for no rows, how many files it holds and the first three of their names; with `s3vars`,
  `s3matched`, `s3label` and `s3partsdir`. A read with no `.dta` or CSV file has no parts and is
  loaded as before.
- **The Parquet part** is phase 1d's query, with one change: a varlist name that no Parquet file
  has selects nothing there rather than failing (the `.dta` or CSV files may have it), and the
  names that did select something go to `s3matched`. A cached part records that, and its cache
  id says the query was lenient, so a strict read never takes it.
- **The ado's `_bucket_parts`** loads each part, adds `_source`, notes its columns and which are
  strings, and saves it in the run folder (`_parts/<i>.dta`). Then Mata checks each varlist name
  selected something somewhere, works out the notes and the columns each part converts, the
  ado converts and saves those parts again, and appends them all into an empty dataset (so
  `c(filename)` names no part file), the varlist's columns in its order and `_source` last.
- **Why Stata appends, not Python:** a `.dta` file's value labels, formats, notes and strLs
  survive only Stata's own `use`; a CSV file's column names are only known once Stata's
  `import delimited` has made them (lower case, valid names). Reading them in Python would need
  pandas or pyreadstat in the lock file, and would lose the labels.
- **`preserve`**, when there are data in memory, is what lets a failure that is only found after
  the parts are loaded leave the data as they were. It costs a copy of those data, only for
  these reads. (Phase 1f: in Stata 16 or newer, a frame of its own instead, and no copy.)
- Two keys that the run folder would write as one file (`` ` `` and `$` both become `_`) get a
  folder each.
- **The config file** is read by `Config` in `bucket_script`, and pre-parsed in full by
  `_bucket_config` in the ado for `uv` and `uv_dirs` (rejecting malformed lines, unclosed quotes,
  duplicate known keys, and empty values with rc 198 before `uv` can run); both read it by the
  same rules:
  a line `key: value`, with a space after the colon as YAML needs; a value in quotes is taken as
  typed between them (no escapes, so a Windows path is safe); a `#` at the start of a line, or
  after a space, starts a comment; a leading `~` is the home folder. The ado finds the file
  (`BUCKET_CONFIG`, else the default) and passes its path, the globals (`g_<key>`), uv and
  `uv_dirs` in the request; `bucket_script` reads the environment itself. The config file's
  values are all checked when it is read; a global's or an environment variable's when used.
- **The AWS files** that a global, `BUCKET_<KEY>` or the config file choose are given to
  botocore's session (`config_file`, `credentials_file`) while a run is under way, not set in the
  environment; boto3 reads `AWS_CONFIG_FILE` and `AWS_SHARED_CREDENTIALS_FILE` itself.

### How to check it works

- pytest: the config parser (quotes, comments, CRLF, no file); an unknown key's warning; each
  kind of bad line or value, naming the key and file; the precedence, level by level; the cache,
  mintd's config, endpoint key and profile, and the AWS files from the config file (a profile
  only the configured credentials file has); mintd's settings off when an endpoint or profile
  is set anywhere; `bucket settings` with each source and no secret (a key ID, a secret, a
  password and a signature in the endpoint); a folder of a Parquet, a `.dta`, a CSV and a text
  file read in parts, with the loading and log lines; a lenient varlist; `where()` naming the
  files, before any call to S3 for a manifest; `.dta` files alone needing no Parquet reader;
  `.dta` and CSV files pinned and cached (a manifest of versions needing no S3); an md5 checked
  for a `.dta` file; keys that would share a local file.
- `run_all.do`: a folder of `.dta` files with a varlist and with `allfiles`; a mixed folder (a
  number in some files and text in others, written exactly; missing columns; the notes); a
  varlist name in no file; `where()`; differing labels (the first file's kept); a `_source`
  column (rc 110); a manifest of a `.dta` file with its md5 and a CSV file, cached, and a wrong
  md5; the config file's endpoint, after an option and a global, its warning and a bad value;
  uv from the config file, and one that does not exist; `bucket settings` and no secrets; a
  child Stata with no uv on its PATH that finds it through the config file's `uv_dirs`. The
  temp-folder checks look only at this session's files, as other Stata sessions may share the
  folder.
- `live.do`: a public folder of `.dta` files, whole, into a scratch cache; a varlist on the
  folder, from the cache; three of them through a manifest, one pinned to its version and md5;
  `where()` on the folder (rc 198); a scratch config file's endpoint and profile, and
  `bucket settings`. It points `BUCKET_CONFIG` at a scratch file, so
  the user's own config file changes nothing.

## Phase 1f: a frame to append in, `generate()` and `bucket settings uv`

### What the user types

```stata
bucket "s3://.../final/", allfiles generate(file) clear     // the source variable is file
bucket settings uv                                          // the uv bucket runs, and from where
```

### What it does

1. **Several files are appended in a frame of their own** (Stata 16 or newer), which then takes
   the current frame's place and name (`frame change`, `frame drop`, `frame rename`). A failure
   leaves the data in memory as they were, with no copy (phase 1e's `preserve` copied them to
   disk) and no file: `c(filename)` is empty, as after phase 1e's append in memory. The current
   frame may have any name (`c(frame)`), and the `frame` prefix works too. While the files are
   appended, memory holds both the data in memory and the appended data. Before Stata 16,
   phase 1e's `preserve` stays. Measured (2026-11-30, `bucket` alone, a public folder of 24
   `.dta` files, 697,955 rows, read again from the cache): 1.5 to 1.7 s, against 0.4.0's 1.85 s.
2. **`generate(newvar)`** names the source variable of a folder or manifest read, as `append`'s
   `generate()` names the one it adds; the default stays `_source`. A column of that name in
   the files is rc 110 (in Parquet files whatever its case, as DuckDB matches names); a name
   Stata does not take is `syntax`'s rc 198. A read of one file adds no such variable, as
   `allfiles` changes nothing there. A cached part of several files is keyed by that name too.
3. **`bucket settings uv`** prints the uv `bucket` runs and where it came from
   (`global BUCKET_UV`, `environment variable BUCKET_UV`, `config file`, `PATH`, `uv_dirs`),
   and returns `r(uv)`, `r(from)` and `r(config)`. It runs no Python (the ado finds uv itself),
   needs no `clear`, and fails as a read would when there is no uv (rc 199). `mintd use` finds
   uv with it, so uv set once for `bucket` serves both.

### Tried and undone: the cache keeping the `.dta` file Stata loads

For `mintd use` to tell cheaply that the data in memory are already the read (its stamps,
`c(changed)` and `c(filename)`, not a hash of every value), a read with `cache` saved what Stata
loaded to the cache as a read-only `.dta` file, in a second run of `bucket_script`, and `use`d
it, so `c(filename)` named it. It was built and measured, then taken out (2026-11-30):

- The hash it avoided is cheap: `_datasignature` took 0.15 s on 697,955 rows. A slow "already
  loaded" that had been blamed on it was a slow lookup.
- Measured on a public folder of 24 `.dta` files (`allfiles cache`, `bucket` alone, without
  then with it): a first read 7.4 s then 8.2 s; read again from the cache 1.85 s then 1.37 s.
  The cache held the 24 files, 41.0 MB, and then one `.dta` file of 116.6 MB (every row has
  all 26 columns of the 24 files).
- A review found that it no longer kept the files read, so another varlist of a folder already
  read downloaded every file again, and that every miss started a second Python process.

So the cache keeps whole files and parts of Parquet files, as in phases 1c and 1d.

### How to check it works

- pytest: `generate()` naming the column of a folder read in part, whole and mixed, rc 110, and
  part of a cached part's key.
- `run_all.do`: a failing mixed read in a frame named `bucket_t` leaves its data, the default
  frame's, and no frame behind; a read through the `frame` prefix; `c(filename)` empty after a
  folder read; `generate()`; `bucket settings uv` from a global and from the config file, and
  its rc 199.
- `live.do`: a folder of `.dta` files read with `allfiles cache` (`c(filename)` empty), then
  from the cache (timed), and with a varlist, from the cache too; a manifest of three of them
  with `generate()`; `bucket settings uv`.

## Phase 2: read a catalog product by name

Moved to its own project, `../mintd-use` (its `DESIGN.md`): `mintd use NAME` in Stata, the Python
and R readers, and the `mintd data locate` contract they share. It uses `bucket` to read.

## Later

- `import parquet` loads a DECIMAL column as text (`1.50`); `bucket` could convert it to a
  double, as it does 64-bit integers.
