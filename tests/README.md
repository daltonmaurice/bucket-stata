# Live tests

`live.do` reads real files from a Wasabi bucket, with the AWS profile mintd uses (`[mintd]`).
It names no bucket or file itself: each part reads what environment variables (or Stata
globals of the same names) name. A part whose variables are not set is skipped, with a line
naming them, so with none set `live.do` only runs `bucket settings` and its own clean-up check.

Point them at PUBLIC files only: `live.do` prints data.

| Variable | What it names | Example (a placeholder) |
|---|---|---|
| `BUCKET_LIVE_FILE` | a small Parquet file (a few MB at most), read whole | `s3://my-bucket/firms/firms.parquet` |
| `BUCKET_LIVE_FILE_VARS` | a few of its columns, as a varlist | `id state year` |
| `BUCKET_LIVE_FILE_WHERE` | a `where()` condition on it that keeps some rows, but not all | `year >= 2020` |
| `BUCKET_LIVE_DTA` | a `.dta` file uploaded in one part, read whole | `s3://my-bucket/firms/firms.dta` |
| `BUCKET_LIVE_DTA_MD5` | its md5, which is its ETag | `0123456789abcdef0123456789abcdef` |
| `BUCKET_LIVE_DTA_VARS` | a varlist of its columns, each of which at least one of `BUCKET_LIVE_DTAS`'s files has too | `id year` |
| `BUCKET_LIVE_DTAS` | a folder of three or more small `.dta` files (tens of MB in all), read whole | `s3://my-bucket/firms/monthly/` |
| `BUCKET_LIVE_FEW` | a folder of a few small Parquet files, read whole | `s3://my-bucket/firms/sample/` |
| `BUCKET_LIVE_LARGE` | a folder of large Parquet files, only ever described or read in part | `s3://my-bucket/firms/yearly/` |
| `BUCKET_LIVE_VARS` | a varlist of `BUCKET_LIVE_LARGE`'s files | `id state year` |
| `BUCKET_LIVE_WHERE` | a `where()` condition on them that keeps a small share of the rows | `state = 'CT'` |

| Part | Needs |
|---|---|
| a Parquet file: whole, in part, described, part of it cached; mintd's settings and a config file | `BUCKET_LIVE_FILE`, `BUCKET_LIVE_FILE_VARS`, `BUCKET_LIVE_FILE_WHERE` |
| a `.dta` file: whole, a varlist, `version()`, `md5()` and the cache; errors (no such file or bucket, a bad profile, bad keys) | `BUCKET_LIVE_DTA`, `BUCKET_LIVE_DTA_MD5`, `BUCKET_LIVE_DTA_VARS` |
| a few Parquet files as one: listed, whole, one column, a manifest | `BUCKET_LIVE_FEW` |
| large Parquet files: listed, read in part (timed), one described | `BUCKET_LIVE_LARGE`, `BUCKET_LIVE_VARS`, `BUCKET_LIVE_WHERE` |
| `.dta` files as one: whole into the cache, from the cache, a varlist, a manifest, `where()` refused | `BUCKET_LIVE_DTAS` and the three `BUCKET_LIVE_DTA` variables |

For example, in a shell:

```sh
export BUCKET_LIVE_FILE="s3://my-bucket/firms/firms.parquet"
export BUCKET_LIVE_FILE_VARS="id state year"
export BUCKET_LIVE_FILE_WHERE="year >= 2020"
export BUCKET_LIVE_DTA="s3://my-bucket/firms/firms.dta"
export BUCKET_LIVE_DTA_MD5="0123456789abcdef0123456789abcdef"
export BUCKET_LIVE_DTA_VARS="id year"
export BUCKET_LIVE_DTAS="s3://my-bucket/firms/monthly/"
export BUCKET_LIVE_FEW="s3://my-bucket/firms/sample/"
export BUCKET_LIVE_LARGE="s3://my-bucket/firms/yearly/"
export BUCKET_LIVE_VARS="id state year"
export BUCKET_LIVE_WHERE="state = 'CT'"
cd tests && stata-mp -b do live.do
```

A file's ETag, which is its md5 when it was uploaded in one part:

```sh
aws s3api head-object --bucket my-bucket --key firms/firms.dta \
    --endpoint-url https://s3.wasabisys.com --profile mintd --query ETag
```
