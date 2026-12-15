* Offline tests for bucket, against a local moto S3 server.
* Run from this folder:   cd tests && stata-mp -b do run_all.do      (writes run_all.log)
* Needs uv, and the dev venv in the parent folder (uv sync).
* bucket runs as users run it: installed with net install, its Python part run by uv.
* No Stata Python: moto is started through shell, and the checks on logs are in Mata.
* The run ends with r(9) if any test failed.

version 14
clear all
set more off
set linesize 200

local tests "`c(pwd)'"
quietly cd ..
local root "`c(pwd)'"
quietly cd "`tests'"
global S3SUPPORT "`tests'/stata_support.py"
global S3PYTHON = cond(c(os) == "Windows", "`root'/.venv/Scripts/python.exe", "`root'/.venv/bin/python")


* ---- helpers --------------------------------------------------------------------------

* support COMMAND SCRATCH [ARG]: tests/stata_support.py, run with the dev venv's Python
program support
    args command scratch arg
    tempfile out
    if c(os) == "Windows" {
        quietly shell ""$S3PYTHON" "$S3SUPPORT" `command' "`scratch'" `arg' > "`out'" 2>&1"
    }
    else {
        quietly shell "$S3PYTHON" "$S3SUPPORT" `command' "`scratch'" `arg' > "`out'" 2>&1
    }
    mata: log_contains(st_local("out"), "stata_support: ok")
    if !`found' {
        type "`out'"
        di as err "stata_support.py `command' failed"
        exit 9
    }
end

* skip "REASON": the test cannot run here; the runner counts it as skipped
program skip
    di as txt `"  (skipped: `0')"'
    global S3SKIP 1
end

* Changed data in memory, to check that a failing bucket leaves them alone
program marker_data
    clear
    set obs 5
    generate marker = 7 * _n
end

program assert_marker_data
    assert _N == 5 & marker[5] == 35 & c(changed)
end

* run_logged COMMAND: runs it, also logging its output to $S3TMP/last.smcl; global S3RC is its rc
program run_logged
    quietly log using "$S3TMP/last.smcl", smcl replace name(last)
    capture noisily `0'
    global S3RC = _rc
    quietly log close last
end

* expect_error RC "TEXT" : COMMAND -- the command fails with return code RC and shows exactly
* one line of error text, which contains TEXT, and no Python traceback
program expect_error
    _on_colon_parse `0'
    local cmd `"`s(after)'"'
    local before `"`s(before)'"'
    gettoken rc before : before
    gettoken want : before
    run_logged `cmd'
    mata: check_error("$S3TMP/last.smcl", st_local("want"))
    di as txt "  -> rc $S3RC, `n_err' line(s) of error text"
    assert $S3RC == `rc'
    assert `n_err' == 1
    assert `has_text'
    assert !`traceback'
end

* found: 1 if a line of the last log, less its SMCL tags, contains (exact: equals) the text
program logged
    syntax anything(name=want) [, exact]
    gettoken want : want
    if "`exact'" != "" mata: log_has_line("$S3TMP/last.smcl", st_local("want"))
    else mata: log_contains("$S3TMP/last.smcl", st_local("want"))
    c_local found `found'
end

* This Stata's files in its temp folder (tempfiles), named St<pid>.<n>, and its bucket run
* folders there, bucket-St<pid>.<n>: other Stata sessions may be using the same temp folder
program temp_state, rclass
    tempfile probe
    mata: st_local("mine", substr(pathbasename(st_local("probe")), 1, strpos(pathbasename(st_local("probe")), ".")))
    if c(os) == "Windows" local mine "ST"    // ST_<n>.tmp: all sessions' names look alike
    local files : dir "`c(tmpdir)'" files "`mine'*"
    mata: st_local("runs", invtokens(dir(c("tmpdir"), "dirs", "bucket-" + st_local("mine") + "*")'))
    return local files `"`files'"'
    return local runs `"`runs'"'
end

mata:
string scalar plain(string scalar line)
{
    string scalar t
    t = line
    t = subinstr(t, "{txt}", ""); t = subinstr(t, "{res}", ""); t = subinstr(t, "{err}", "")
    t = subinstr(t, "{com}", ""); t = subinstr(t, "{sf}", ""); t = subinstr(t, "{ul off}", "")
    t = subinstr(t, "{bf}", "")
    return(t)
}

void check_error(string scalar path, string scalar want)
{
    string colvector lines
    real scalar i, n, has, tb

    lines = cat(path)
    n = has = tb = 0
    for (i = 1; i <= rows(lines); i++) {
        if (strpos(lines[i], "Traceback")) tb = 1
        if (strpos(lines[i], "{err}") & strtrim(plain(lines[i])) != "") {
            n++
            if (strpos(plain(lines[i]), want)) has = 1
        }
    }
    st_local("n_err", strofreal(n))
    st_local("has_text", strofreal(has))
    st_local("traceback", strofreal(tb))
}

// nlinks and link1, link2, ...: the commands of the {stata} links in the log
void log_links(string scalar path)
{
    string colvector lines
    string scalar open, close, rest
    real scalar i, n, p, q

    open = "{stata " + char(96) + char(34)
    close = char(34) + char(39) + ":"
    lines = cat(path)
    n = 0
    for (i = 1; i <= rows(lines); i++) {
        rest = lines[i]
        while ((p = strpos(rest, open))) {
            rest = substr(rest, p + strlen(open), .)
            q = strpos(rest, close)
            n++
            st_local("link" + strofreal(n), substr(rest, 1, q - 1))
            rest = substr(rest, q + strlen(close), .)
        }
    }
    st_local("nlinks", strofreal(n))
}

void log_contains(string scalar path, string scalar want)
{
    string colvector lines
    real scalar i

    lines = fileexists(path) ? cat(path) : J(0, 1, "")
    for (i = 1; i <= rows(lines); i++) {
        if (strpos(lines[i], want) | strpos(plain(lines[i]), want)) {
            st_local("found", "1")
            return
        }
    }
    st_local("found", "0")
}

// found: 1 if a line of the log at path contains both a and b, as a row of bucket settings does
void log_row(string scalar path, string scalar a, string scalar b)
{
    string colvector lines
    real scalar i

    lines = fileexists(path) ? cat(path) : J(0, 1, "")
    for (i = 1; i <= rows(lines); i++) {
        if (strpos(lines[i], a) & strpos(lines[i], b)) {
            st_local("found", "1")
            return
        }
    }
    st_local("found", "0")
}

// nfiles: the number of files in the cache folder, $BUCKET_CACHE, temp files included
void cache_files()
{
    st_local("nfiles", strofreal(count_files(st_global("BUCKET_CACHE"))))
}

real scalar count_files(string scalar path)
{
    string colvector items, files
    real scalar i, n

    if (!direxists(path)) return(0)
    files = dir(path, "files", "*")
    n = rows(files) - sum(files :== ".bucket-cache") - sum(files :== ".bucket-part")  // bucket's own, not cached files
    items = dir(path, "dirs", "*", 1)
    for (i = 1; i <= rows(items); i++) n = n + count_files(items[i])
    return(n)
}

// The marker bucket.ado writes once uv has run bucket_script with this lock file, as it names it
string scalar uv_marker(string scalar lock, string scalar home)
{
    real scalar fh
    string scalar text, chunk

    fh = fopen(lock, "r")
    text = ""
    while ((chunk = fread(fh, 65536)) != J(0, 0, "")) text = text + chunk
    fclose(fh)
    return(pathjoin(c("tmpdir"), "bucket-uv-ready-" + strofreal(hash1(text + char(10) + c("username") + char(10) + home), "%12.0f")))
}

void log_has_line(string scalar path, string scalar want)
{
    string colvector lines
    real scalar i

    lines = cat(path)
    for (i = 1; i <= rows(lines); i++) {
        if (plain(lines[i]) == want) {
            st_local("found", "1")
            return
        }
    }
    st_local("found", "0")
}
end


* ---- tests: phase 1 -------------------------------------------------------------------

program t_installed
    * net install put the ado-file, help, script and lock side by side in PLUS/b
    foreach f in bucket.ado bucket.sthlp bucket_script bucket_script.lock {
        confirm file "`c(sysdir_plus)'b/`f'"
    }
    quietly findfile bucket.ado
    assert "`r(fn)'" == "`c(sysdir_plus)'b/bucket.ado"
    bucket "s3://bucket-test/files/small.csv", $EP clear
    assert _N == 2
end

program t_first_call_notice
    * The note shows until uv has run bucket_script with this lock file once, in any session: a
    * marker named by the lock file's hash says it has
    local notice "(the bucket command runs its Python part with uv; a first run on this computer installs Python and packages, which can take a minute)"
    local home : environment `=cond(c(os) == "Windows", "USERPROFILE", "HOME")'
    quietly findfile bucket_script.lock
    mata: st_local("marker", uv_marker(st_global("r(fn)"), st_local("home")))
    capture erase "`marker'"
    run_logged bucket "s3://bucket-test/files/small.csv", $EP clear
    logged "`notice'", exact
    assert `found'
    confirm file "`marker'"
    run_logged bucket "s3://bucket-test/files/small.csv", $EP clear
    logged "`notice'", exact
    assert !`found'
    * a run in which uv could not run bucket_script leaves no marker
    erase "`marker'"
    local keep "$BUCKET_UV"
    global BUCKET_UV "$S3UV_OFFLINE"
    capture bucket "s3://bucket-test/files/small.csv", $EP clear
    global BUCKET_UV "`keep'"
    capture confirm file "`marker'"
    assert _rc
    bucket "s3://bucket-test/files/small.csv", $EP clear
    confirm file "`marker'"
end

program t_dta
    bucket "s3://bucket-test/files/auto.dta", $EP clear
    assert r(url) == "s3://bucket-test/files/auto.dta"
    assert r(size) == $S3SIZE_AUTO & r(fetched) == r(size)
    assert "`r(version_id)'" != ""
    assert r(cached) == 0 & `"`r(path)'"' == `"`c(filename)'"'   // the temp file, now deleted
    assert r(nfiles) == 1
    assert _N == 74 & make[1] == "AMC Concord" & price[1] == 4099
    * before the load, the rows and about how much memory they take
    run_logged bucket "s3://bucket-test/files/auto.dta", $EP clear
    logged "(loading 74 rows of 12 columns, about $S3HUMAN_AUTO in Stata)", exact
    assert `found'
end

program t_parquet
    bucket "s3://bucket-test/files/small.parquet", $EP clear
    assert r(url) == "s3://bucket-test/files/small.parquet" & r(fetched) == r(size)
    assert _N == 3 & x[2] == 2 & s[3] == "c" & missing(v[2])
end

program t_csv
    bucket "s3://bucket-test/files/small.csv", $EP clear
    assert r(url) == "s3://bucket-test/files/small.csv"
    assert _N == 2 & id[2] == 2 & name[2] == "b"
end

program t_unsupported_type
    marker_data
    expect_error 198 "it reads .dta, .parquet and .csv files" : bucket "s3://bucket-test/files/notes.txt", $EP clear
    assert_marker_data
end

program t_folder_with_one_file
    foreach url in "s3://bucket-test/one/" "s3://bucket-test/one" {
        bucket "`url'", $EP clear
        assert r(url) == "s3://bucket-test/one/only.dta"
        assert _N == 74
    }
end

program t_folder_with_several_files
    marker_data
    expect_error 198 "s3://bucket-test/several/ holds 3 files: click one above" : ///
        bucket "s3://bucket-test/several/", $EP clear
    assert_marker_data
    * each file is a link that runs bucket on it with the same options
    mata: log_links("$S3TMP/last.smcl")
    assert `nlinks' == 3
    assert `"`link1'"' == `"bucket "s3://bucket-test/several/a.dta", endpoint($S3ENDPOINT) clear"'
    assert `"`link2'"' == `"bucket "s3://bucket-test/several/b.csv", endpoint($S3ENDPOINT) clear"'
    assert `"`link3'"' == `"bucket "s3://bucket-test/several/sub/c.parquet", endpoint($S3ENDPOINT) clear"'
    `link3'
    assert _N == 3 & r(url) == "s3://bucket-test/several/sub/c.parquet"
    * below the files: their size, and how to read part of the largest Parquet file
    logged "(3 files, "
    assert `found'
    logged `"{cmd:bucket} {it:varlist} {cmd:using "s3://bucket-test/several/sub/c.parquet", where("}{it:condition}{cmd:") endpoint($S3ENDPOINT) clear}"'
    assert `found'
end

program t_listing_shows_odd_names
    * a file name with a quote, double quotes, a dollar sign and braces comes back intact,
    * as plain text: in a link they would break the link, or the command it runs
    run_logged bucket "s3://bucket-test/odd/", $EP clear
    assert $S3RC == 198
    local want = "it's " + char(34) + "odd" + char(34) + " " + char(36) + "x {c -(}y{c )-}.csv"
    mata: log_contains("$S3TMP/last.smcl", st_local("want"))
    assert `found'
    * the other two are links; a click on the one with a quote, parentheses and a comma loads it
    mata: log_links("$S3TMP/last.smcl")
    assert `nlinks' == 2
    assert `"`link1'"' == `"bucket "s3://bucket-test/odd/it's (odd), too.csv", endpoint($S3ENDPOINT) clear"'
    assert `"`link2'"' == `"bucket "s3://bucket-test/odd/plain.csv", endpoint($S3ENDPOINT) clear"'
    `link1'
    assert _N == 2 & r(url) == "s3://bucket-test/odd/it's (odd), too.csv"
end

program t_keys_with_line_ends
    * A key holding CRs cannot add a line to the result do-file, which would run as a command
    * (here global S3INJECTED 1): not when loaded, nor when listed
    local key = "x" + char(13) + "global S3INJECTED 1" + char(13) + "*.csv"
    global S3INJECTED
    bucket "s3://bucket-test/inject/", $EP clear
    assert _N == 2 & "$S3INJECTED" == ""
    assert r(url) == "s3://bucket-test/inject/`key'"
    run_logged bucket "s3://bucket-test/inject2/", $EP clear
    assert $S3RC == 198 & "$S3INJECTED" == ""
    * and it is listed without a link
    mata: log_links("$S3TMP/last.smcl")
    assert `nlinks' == 1
    assert `"`link1'"' == `"bucket "s3://bucket-test/inject2/a.csv", endpoint($S3ENDPOINT) clear"'
end

program t_keys_with_macros
    * Stata expands a macro reference held in a macro: a key holding `=...' (here writing a file)
    * or $name must come back as typed, not run or expand
    local pwned "`c(tmpdir)'bucket-pwned.txt"
    capture erase "`pwned'"
    bucket "s3://bucket-test/inject3/", $EP clear
    assert _N == 2 & !fileexists("`pwned'")
    local key = "x" + char(96) + "=filewrite(c(tmpdir)+" + char(34) + "bucket-pwned.txt" + char(34) + "," ///
        + char(34) + "1" + char(34) + ")" + char(39) + char(36) + "S3TMP.csv"
    mata: assert(st_global("r(url)") == "s3://bucket-test/inject3/" + st_local("key"))
    * the local file's name has _ for ` and $, since import delimited expands its file name again
    mata: assert(!strpos(st_global("r(path)"), char(96)) & !strpos(st_global("r(path)"), char(36)))
end

program t_missing
    marker_data
    expect_error 601 "file s3://bucket-test/files/nope.dta not found" : bucket "s3://bucket-test/files/nope.dta", $EP clear
    expect_error 601 "file s3://bucket-test/empty/ not found" : bucket "s3://bucket-test/empty/", $EP clear
    expect_error 601 "there is no bucket no-such-bucket" : bucket "s3://no-such-bucket/x.dta", $EP clear
    assert_marker_data
end

program t_no_clear_with_changed_data
    marker_data
    expect_error 4 "no; dataset in memory has changed since last saved" : bucket "s3://bucket-test/files/auto.dta", $EP
    assert_marker_data
    * as with use, unchanged data need no clear
    sysuse auto, clear
    bucket "s3://bucket-test/files/small.csv", $EP
    assert _N == 2
end

program t_returns
    * a bucket without versioning
    bucket "s3://bucket-plain/auto.dta", $EP clear
    assert r(url) == "s3://bucket-plain/auto.dta"
    assert r(size) == $S3SIZE_AUTO
    assert "`r(version_id)'" == ""
    * the line for the log, with and without a version
    bucket "s3://bucket-test/files/auto.dta", $EP clear
    local version `"`r(version_id)'"'
    run_logged bucket "s3://bucket-test/files/auto.dta", $EP clear
    logged `"bucket: s3://bucket-test/files/auto.dta ($S3HUMAN_AUTO, S3 version `version')"', exact
    assert `found'
    run_logged bucket "s3://bucket-plain/auto.dta", $EP clear
    logged "bucket: s3://bucket-plain/auto.dta ($S3HUMAN_AUTO)", exact
    assert `found'
end

program t_key_with_spaces
    bucket "s3://bucket-test/with space/my file.dta", $EP clear
    assert r(url) == "s3://bucket-test/with space/my file.dta"
    assert _N == 74
end

program t_endpoint_from_profile
    * profile withendpoint sets endpoint_url in the AWS config file
    bucket "s3://bucket-test/files/small.csv", profile(withendpoint) clear
    assert _N == 2
end

program t_mintd_defaults
    * no profile() and no endpoint(): mintd's settings (here a test mintd config, which
    * points at the moto server, and a [mintd] profile)
    bucket "s3://bucket-test/files/small.csv", clear
    assert _N == 2 & r(url) == "s3://bucket-test/files/small.csv"
end

program t_failures_are_one_line
    marker_data
    * the files named are those AWS_CONFIG_FILE and AWS_SHARED_CREDENTIALS_FILE choose, not ~/.aws
    expect_error 672 "AWS profile nosuch not found in $S3AWS_CONFIG or $S3AWS_CREDENTIALS" : ///
        bucket "s3://bucket-test/files/auto.dta", $EP profile(nosuch) clear
    expect_error 672 "no AWS credentials found for profile nokeys" : ///
        bucket "s3://bucket-test/files/auto.dta", $EP profile(nokeys) clear
    expect_error 677 "could not reach http://127.0.0.1:1" : ///
        bucket "s3://bucket-test/files/auto.dta", endpoint(http://127.0.0.1:1) clear
    expect_error 198 "is not a URL" : ///
        bucket "s3://bucket-test/files/auto.dta", endpoint(s3.wasabisys.com) clear
    expect_error 198 "is not an S3 path" : bucket "bucket-test/files/auto.dta", $EP clear
    assert_marker_data
end

program t_bad_credentials
    marker_data
    support auth "$S3TMP" on
    capture noisily {
        expect_error 672 "access denied to s3://bucket-test/files/auto.dta with profile bad" : ///
            bucket "s3://bucket-test/files/auto.dta", $EP profile(bad) clear
        expect_error 672 "S3 rejected the AWS credentials with profile bad (InvalidAccessKeyId)" : ///
            bucket "s3://bucket-test/several/", $EP profile(bad) clear
    }
    local rc = _rc
    support auth "$S3TMP" off
    assert_marker_data
    exit `rc'
end


* ---- tests: the temp file mirrors the source, and goes away ----------------------------

program t_mirrored_path
    temp_state
    local runs `"`r(runs)'"'
    bucket "s3://bucket-test/files/auto.dta", $EP clear
    local file `"`c(filename)'"'
    di as txt `"  c(filename): `file'"'
    assert strpos(`"`file'"', "`c(tmpdir)'") == 1
    local sep $S3RUNSEP
    assert ustrregexm(`"`file'"', "`sep'bucket-[^/\\]+`sep'bucket-test`sep'files`sep'auto\.dta$")
    capture confirm file `"`file'"'
    assert _rc                                  // deleted with its run folder
    temp_state
    assert `"`r(runs)'"' == `"`runs'"'
    * a load that fails names the source in its message (Stata's own message, from use)
    run_logged bucket "s3://bucket-test/files/corrupt.dta", $EP clear
    assert $S3RC == 610
    logged "bucket-test`c(dirsep)'files`c(dirsep)'corrupt.dta"
    assert `found'
    logged "not Stata format"
    assert `found'
end

program t_long_key
    bucket "s3://bucket-test/$S3LONGKEY", $EP clear
    assert _N == 74
    local file `"`c(filename)'"'
    di as txt `"  c(filename) (`=strlen(`"`file'"')' characters): `file'"'
    assert ustrregexm(`"`file'"', "the-file-name\.dta$")
    if c(os) == "Windows" assert strlen(`"`file'"') <= 259
    else assert strpos(`"`file'"', "bucket-test/$S3LONGKEY")
end

program t_temp_files_deleted
    tempfile probe
    assert strpos(`"`probe'"', "`c(tmpdir)'") == 1
    temp_state
    local files `"`r(files)'"'
    local runs `"`r(runs)'"'
    * success: a whole file, and part of a Parquet file
    bucket "s3://bucket-test/files/small.parquet", $EP clear
    bucket x using "s3://bucket-test/files/small.parquet", where("x > 1") $EP clear
    * failure: before the download, while reading, and after the download
    rcof `"noisily bucket "s3://bucket-test/files/nope.dta", $EP clear"' == 601
    rcof `"noisily bucket using "s3://bucket-test/files/small.parquet", where("x = = 1") $EP clear"' == 198
    rcof `"noisily bucket "s3://bucket-test/files/corrupt.dta", $EP clear"' == 610
    temp_state
    assert `"`r(files)'"' == `"`files'"'
    assert `"`r(runs)'"' == `"`runs'"'
end


* ---- tests: part of a Parquet file -----------------------------------------------------

program t_varlist_parquet
    bucket x s using "s3://bucket-test/files/small.parquet", $EP clear
    confirm variable x s
    capture confirm variable v
    assert _rc == 111
    assert _N == 3 & s[3] == "c"
end

program t_where_parquet
    bucket using "s3://bucket-test/files/small.parquet", where("x >= 2") $EP clear
    confirm variable x s v
    assert _N == 2 & x[1] == 2 & x[2] == 3
end

program t_varlist_and_where
    bucket s using "s3://bucket-test/files/small.parquet", where(v IS NULL OR x = 3) $EP clear
    describe, varlist
    assert "`r(varlist)'" == "s"
    assert _N == 2 & s[1] == "b" & s[2] == "c"
    * a SQL quoted column name in where() reaches DuckDB with its quotes
    bucket s using "s3://bucket-test/files/small.parquet", where("x" > 1) $EP clear
    assert _N == 2
end

program t_bytes_fetched
    bucket zip using "s3://bucket-test/files/big.parquet", $EP clear
    local all = r(fetched)
    di as txt "  zip, all rows: fetched `all' of " r(size) " bytes"
    assert _N == 100000
    assert r(fetched) < r(size) / 5
    bucket zip using "s3://bucket-test/files/big.parquet", where("state = 'CT'") $EP clear
    di as txt "  zip, state CT: fetched " r(fetched) " of " r(size) " bytes"
    assert _N == 20000
    assert r(fetched) < `all' / 2
    run_logged bucket zip state using "s3://bucket-test/files/big.parquet", where("state = 'CT'") $EP clear
    logged "bucket: s3://bucket-test/files/big.parquet (4.6 MB file, fetched "
    assert `found'
    logged ", 2 of 4 columns, S3 version "
    assert `found'
end

program t_no_matching_rows
    * an empty dataset with the columns, typed as a full load of the file types them
    bucket "s3://bucket-test/files/small.parquet", $EP clear
    foreach v in x s v {
        local full_`v' : type `v'
    }
    bucket x s v using "s3://bucket-test/files/small.parquet", where("x > 100") $EP clear
    assert _N == 0
    foreach v in x s v {
        local type : type `v'
        di as txt "  `v': `type' (full load: `full_`v'')"
        assert "`type'" == "`full_`v''" | (substr("`type'", 1, 3) == "str" & substr("`full_`v''", 1, 3) == "str")
    }
end

program t_bad_where
    marker_data
    expect_error 198 "where(): Parser Error" : ///
        bucket using "s3://bucket-test/files/small.parquet", where("x = = 1") $EP clear
    expect_error 198 "where(): Conversion Error" : ///
        bucket using "s3://bucket-test/files/small.parquet", where("x = 'abc'") $EP clear
    assert_marker_data
end

program t_unknown_column
    marker_data
    expect_error 111 "variable nope not found in s3://bucket-test/files/small.parquet" : ///
        bucket x nope using "s3://bucket-test/files/small.parquet", $EP clear
    expect_error 111 `"where(): Binder Error: Referenced column "nope" not found"' : ///
        bucket using "s3://bucket-test/files/small.parquet", where("nope > 1") $EP clear
    assert_marker_data
end

program t_varlist_dta
    bucket make price using "s3://bucket-test/files/auto.dta", $EP clear
    describe, varlist
    assert "`r(varlist)'" == "make price"
    assert _N == 74
    marker_data
    expect_error 111 "variable nope not found" : bucket make nope using "s3://bucket-test/files/auto.dta", $EP clear
end

program t_where_dta_and_varlist_csv
    marker_data
    expect_error 198 "where() works only with .parquet files" : ///
        bucket using "s3://bucket-test/files/auto.dta", where("price > 5000") $EP clear
    expect_error 198 "is a CSV file, which the bucket command reads whole" : ///
        bucket id using "s3://bucket-test/files/small.csv", $EP clear
    expect_error 198 "is a CSV file, which the bucket command reads whole" : ///
        bucket using "s3://bucket-test/files/small.csv", where("id = 1") $EP clear
    assert_marker_data
end

program t_folder_of_dta_files
    * a varlist on a folder of .dta files reads them all as one, each with the varlist, and _source
    bucket make price using "s3://bucket-test/dtas/", $EP clear
    assert _N == 148 & r(nfiles) == 2 & r(url) == "s3://bucket-test/dtas/" & `"`r(path)'"' == ""
    * appended, so c(filename) names no file (none in the run folder, which is deleted)
    assert `"`c(filename)'"' == ""
    assert r(fetched) == 2 * $S3SIZE_AUTO & r(size) == r(fetched) & r(cached) == 0 & "`r(version_id)'" == ""
    describe, varlist
    assert "`r(varlist)'" == "make price _source"
    assert _source[1] == "dtas/a.dta" & _source[148] == "dtas/b.dta" & make[75] == "AMC Concord"
    assert "`: variable label price'" == "Price"
    run_logged bucket make price using "s3://bucket-test/dtas/", $EP clear
    foreach line in "(loading 148 rows from 2 files, at most " "bucket: s3://bucket-test/dtas/ (2 .dta files, " {
        logged "`line'"
        assert `found'
    }
    * allfiles reads them whole
    bucket "s3://bucket-test/dtas/", allfiles $EP clear
    assert _N == 148 & c(k) == 13
    assert "`: value label foreign'" == "origin"
end


* ---- tests: version(), md5() and the cache ---------------------------------------------

program t_version
    bucket "s3://bucket-test/files/versions.csv", $EP clear
    assert _N == 2 & name[1] == "new"
    bucket "s3://bucket-test/files/versions.csv", version($S3VERSION_OLD) $EP clear
    assert _N == 1 & name[1] == "old"
    assert "`r(version_id)'" == "$S3VERSION_OLD" & r(cached) == 0
    run_logged bucket "s3://bucket-test/files/versions.csv", version($S3VERSION_OLD) $EP clear
    logged "bucket: s3://bucket-test/files/versions.csv (14 B, S3 version $S3VERSION_OLD)", exact
    assert `found'
end

program t_version_missing
    marker_data
    expect_error 601 "file s3://bucket-test/files/versions.csv not found at S3 version nosuchversion" : ///
        bucket "s3://bucket-test/files/versions.csv", version(nosuchversion) $EP clear
    expect_error 601 "file s3://bucket-plain/auto.dta not found at S3 version $S3VERSION_OLD" : ///
        bucket "s3://bucket-plain/auto.dta", version($S3VERSION_OLD) $EP clear
    expect_error 198 "version() needs the path of one file" : ///
        bucket "s3://bucket-test/several/", version($S3VERSION_OLD) $EP clear
    expect_error 198 "version() needs the path of one file, and s3://bucket-test/several is a folder" : ///
        bucket "s3://bucket-test/several", version($S3VERSION_OLD) $EP clear
    assert_marker_data
end

program t_md5
    bucket "s3://bucket-test/files/versions.csv", version($S3VERSION_OLD) md5($S3MD5_OLD) $EP clear
    assert _N == 1 & name[1] == "old"
    * the latest version has another md5: an error, the file deleted, nothing cached or left over
    bucket cache clear
    temp_state
    local runs `"`r(runs)'"'
    marker_data
    expect_error 639 "does not match md5($S3MD5_OLD): its md5 is " : ///
        bucket "s3://bucket-test/files/versions.csv", md5($S3MD5_OLD) cache $EP clear
    assert_marker_data
    mata: cache_files()
    assert `nfiles' == 0
    temp_state
    assert `"`r(runs)'"' == `"`runs'"'
    expect_error 198 "md5(abc) is not an md5" : bucket "s3://bucket-test/files/versions.csv", md5(abc) $EP clear
    expect_error 198 "md5() checks a whole file" : ///
        bucket x using "s3://bucket-test/files/small.parquet", md5($S3MD5_OLD) $EP clear
    assert_marker_data
end

program t_cache
    bucket cache clear
    temp_state
    local files `"`r(files)'"'
    local runs `"`r(runs)'"'
    * the first read downloads the file into the cache
    bucket "s3://bucket-test/files/auto.dta", cache $EP clear
    assert r(cached) == 0 & r(fetched) == r(size)
    local path `"`r(path)'"'
    local version `"`r(version_id)'"'
    di as txt `"  r(path): `path'"'
    local sep $S3RUNSEP
    assert strpos(`"`path'"', "$BUCKET_CACHE") == 1
    assert ustrregexm(`"`path'"', "`sep'[0-9a-f]{32}`sep'bucket-test`sep'files`sep'auto\.dta$")
    assert `"`c(filename)'"' == `"`path'"'
    confirm file `"`path'"'
    * the second reads it from there
    bucket "s3://bucket-test/files/auto.dta", cache $EP clear
    assert r(cached) == 1 & r(fetched) == 0 & r(size) == $S3SIZE_AUTO & `"`r(path)'"' == `"`path'"'
    assert _N == 74 & make[1] == "AMC Concord"
    run_logged bucket "s3://bucket-test/files/auto.dta", cache $EP clear
    logged `"bucket: s3://bucket-test/files/auto.dta ($S3HUMAN_AUTO, S3 version `version', from the cache)"', exact
    assert `found'
    * with version(), a cached file needs no S3 at all: an unknown profile would fail if S3 were called
    bucket "s3://bucket-test/files/auto.dta", version(`version') cache $EP profile(nosuch) clear
    assert r(cached) == 1 & `"`r(path)'"' == `"`path'"' & _N == 74
    * the cached file is read-only, so save, replace cannot overwrite it
    replace price = 0 in 1
    rcof "noisily save, replace" == 608
    * a different endpoint misses the cache (no cross-endpoint cache poisoning)
    expect_error 677 "could not reach http://127.0.0.1:1" : ///
        bucket "s3://bucket-test/files/auto.dta", version(`version') cache endpoint(http://127.0.0.1:1) clear
    temp_state
    assert `"`r(files)'"' == `"`files'"'
    assert `"`r(runs)'"' == `"`runs'"'
end

program t_cache_parts
    * part of a Parquet file is cached by S3 version, varlist and where(); nothing without a version
    bucket cache clear
    bucket x using "s3://bucket-test/files/small.parquet", where("x > 1") cache $EP clear
    assert r(cached) == 0 & _N == 2
    local version `"`r(version_id)'"'
    local path `"`r(path)'"'
    assert strpos(`"`path'"', "$BUCKET_CACHE") == 1
    bucket x using "s3://bucket-test/files/small.parquet", where("x > 1") cache $EP clear
    assert r(cached) == 1 & r(fetched) == 0 & _N == 2 & `"`r(path)'"' == `"`path'"'
    run_logged bucket x using "s3://bucket-test/files/small.parquet", where("x > 1") cache $EP clear
    logged `", 1 of 3 columns, S3 version `version', from the cache)"'
    assert `found'
    * with version(), no call to S3: an unknown profile would fail if S3 were called
    bucket x using "s3://bucket-test/files/small.parquet", where("x > 1") version(`version') cache $EP profile(nosuch) clear
    assert r(cached) == 1 & _N == 2
    * a different endpoint misses the cache
    expect_error 677 "could not reach http://127.0.0.1:1" : ///
        bucket x using "s3://bucket-test/files/small.parquet", where("x > 1") version(`version') cache endpoint(http://127.0.0.1:1) clear
    * another where() is another part
    bucket x using "s3://bucket-test/files/small.parquet", where("x > 2") cache $EP clear
    assert r(cached) == 0 & _N == 1
    * a .dta read with a varlist downloads the whole file, which the cache keeps
    bucket make price using "s3://bucket-test/files/auto.dta", cache $EP clear
    assert r(cached) == 0 & _N == 74
    bucket make using "s3://bucket-test/files/auto.dta", cache $EP clear
    assert r(cached) == 1
    * nothing from a bucket without versions
    bucket "s3://bucket-plain/auto.dta", cache $EP clear
    assert r(cached) == 0 & "`r(version_id)'" == ""
    mata: cache_files()
    assert `nfiles' == 3
end

program t_cache_clear
    bucket cache clear
    bucket "s3://bucket-test/files/auto.dta", cache $EP clear
    local path `"`r(path)'"'
    bucket "s3://bucket-test/files/small.csv", cache $EP clear
    run_logged bucket cache clear
    assert $S3RC == 0
    logged "bucket: cleared the cache in "
    assert `found'
    logged " (2 files, "
    assert `found'
    capture confirm file `"`path'"'
    assert _rc
    mata: cache_files()
    assert `nfiles' == 0
    bucket "s3://bucket-test/files/auto.dta", cache $EP clear
    assert r(cached) == 0
end


* ---- tests: what research assistants ran into -------------------------------------------

program t_check_order
    * changed data and no clear: rc 4 before any call to S3, even to an endpoint that cannot be reached
    marker_data
    expect_error 4 "no; dataset in memory has changed since last saved" : ///
        bucket "s3://bucket-test/files/auto.dta", endpoint(http://127.0.0.1:1)
    expect_error 4 "no; dataset in memory has changed since last saved" : ///
        bucket id using "s3://bucket-test/core/", where("state = 'CT'") endpoint(http://127.0.0.1:1)
    * bucket describe loads nothing, so it needs no clear
    bucket describe using "s3://bucket-test/files/small.parquet", $EP
    assert_marker_data
end

program t_uv_not_uv
    * BUCKET_UV runs, but is not uv and prints nothing: the error says so, not "messages are above"
    local keep "$BUCKET_UV"
    global BUCKET_UV "$S3UV_SILENT"
    capture noisily {
        expect_error 199 "ran but printed nothing, and did not run the bucket command's Python part" : ///
            bucket "s3://bucket-test/files/small.csv", $EP clear
        logged "uv's messages are above"
        assert !`found'
    }
    local rc = _rc
    global BUCKET_UV "`keep'"
    exit `rc'
end

program t_int64
    * 64-bit integers past a long load as doubles (or decimal text past 2^53), not hexadecimal text
    run_logged bucket "s3://bucket-test/files/wide.parquet", $EP clear
    assert $S3RC == 0
    logged "(bucket converted 64-bit integer columns that a Stata long cannot hold: mid to double, big to text, ubig to text)", exact
    assert `found'
    assert "`:type fits'" == "long" & "`:type mid'" == "double"
    confirm string variable big ubig
    assert fits[2] == 2147483620 & mid[2] == 3000000000 & mid[3] == -9007199254740992
    assert big[2] == "9007199254740993" & ubig[2] == "18446744073709551615" & big[1] == "1"
    * the same in part of the file
    bucket id mid using "s3://bucket-test/files/wide.parquet", where("id > 1") $EP clear
    assert _N == 2 & "`:type mid'" == "double" & mid[1] == 3000000000
end

program t_folder_read
    * a varlist or where() reads every Parquet file under a folder as one dataset, with _source
    bucket id entity using "s3://bucket-test/core/", where("state = 'CT'") $EP clear
    assert _N == 3 & r(nfiles) == 3 & r(url) == "s3://bucket-test/core/" & "`r(version_id)'" == ""
    assert r(fetched) > 0 & r(cached) == 0
    describe, varlist
    assert "`r(varlist)'" == "id entity _source"
    sort id
    assert id[1] == "1003" & entity[1] == "1.0" & _source[1] == "core/core_2007.parquet"
    assert id[3] == "1007" & _source[3] == "core/core_2021.parquet"
    run_logged bucket id entity using "s3://bucket-test/core/", where("state = 'CT'") $EP clear
    foreach line in "(left out 1 file that is not .dta, .parquet or .csv: readme.txt)" ///
        "column id is BIGINT in 2 files and VARCHAR in 1 file (core_2007.parquet): read as VARCHAR (a string in Stata)" ///
        "(loading 3 rows of 3 columns, about " "bucket: s3://bucket-test/core/ (3 Parquet files, " {
        logged "`line'"
        assert `found'
    }
    * allfiles reads them whole
    bucket "s3://bucket-test/core/", allfiles $EP clear
    assert _N == 5 & r(nfiles) == 3 & r(fetched) == r(size)
    confirm variable id entity startdate state _source
    * a folder of a .dta, a CSV and a Parquet file: all three; x, in the Parquet file alone, is
    * missing for the others' rows
    bucket x using "s3://bucket-test/several/", $EP clear
    assert _N == 79 & r(nfiles) == 3
    assert _source[1] == "several/sub/c.parquet" & x[3] == 3 & _source[4] == "several/a.dta" & missing(x[4])
    assert _source[79] == "several/b.csv"
end

program t_manifest
    * manifest(): a text file of s3:// paths, each with its S3 version and md5 if known, tab-separated
    local mf "$S3TMP/files.txt"
    tempname fh
    file open `fh' using "`mf'", write text replace
    file write `fh' "# three files, the newest version of each" _n
    foreach y in 2007 2020 2021 {
        file write `fh' "s3://bucket-test/core/core_`y'.parquet" _n
    }
    file close `fh'
    bucket id, manifest("`mf'") where("state = 'CT'") $EP clear
    assert _N == 3 & r(nfiles) == 3 & "`r(url)'" == ""
    describe, varlist
    assert "`r(varlist)'" == "id _source"
    bucket, manifest("`mf'") $EP clear
    assert _N == 5
    * a relative path is the working folder's
    local here "`c(pwd)'"
    quietly cd "$S3TMP"
    capture noisily bucket, manifest(files.txt) $EP clear
    local rc = _rc
    quietly cd "`here'"
    assert `rc' == 0 & _N == 5
    marker_data
    expect_error 601 "files-none.txt) not found" : bucket, manifest("$S3TMP/files-none.txt") $EP clear
    expect_error 198 "give either manifest() or a path after using, not both" : ///
        bucket x using "s3://bucket-test/files/small.parquet", manifest("`mf'") $EP clear
    assert_marker_data
end

program t_describe
    * columns, types, rows and size from the footer alone; nothing in memory changes
    marker_data
    bucket describe using "s3://bucket-test/files/big.parquet", $EP
    assert_marker_data
    assert r(N) == 100000 & r(k) == 4 & "`r(varlist)'" == "id state zip note"
    assert r(fetched) < r(size) / 20 & r(url) == "s3://bucket-test/files/big.parquet"
    run_logged bucket describe using "s3://bucket-test/files/big.parquet", $EP
    logged "  100,000 rows, 4 columns, 10 row groups", exact
    assert `found'
    logged "bucket: s3://bucket-test/files/big.parquet (4.6 MB, S3 version "
    assert `found'
    expect_error 198 "is not a .parquet file" : bucket describe using "s3://bucket-test/files/auto.dta", $EP
    * a folder: each file a link that describes it
    run_logged bucket describe using "s3://bucket-test/core/", $EP
    assert $S3RC == 198
    mata: log_links("$S3TMP/last.smcl")
    assert `nlinks' == 4
    assert `"`link1'"' == `"bucket describe using "s3://bucket-test/core/core_2007.parquet", endpoint($S3ENDPOINT)"'
    `link1'
    assert r(N) == 2 & "`r(varlist)'" == "id entity startdate state"
    assert_marker_data
end

program t_memory
    * out of memory: rc 909, with what to do, not import parquet's rc 3598
    clear
    local keep = c(max_memory)
    local keepsegment = c(segmentsize)
    set segmentsize 1m
    set max_memory 32m
    capture noisily {
        run_logged bucket "s3://bucket-test/files/many.parquet", $EP clear
        assert $S3RC == 909
        logged "(loading 400,000 rows of 2 columns, about 52.0 MB in Stata)", exact
        assert `found'
        logged "not enough memory to load 400,000 rows (about 52.0 MB): read fewer columns or rows (a varlist, or where() for a Parquet file), or raise the limit with set max_memory"
        assert `found'
    }
    local rc = _rc
    set max_memory `keep'
    set segmentsize `keepsegment'
    exit `rc'
end

program t_where_hints
    * DuckDB's suggestion is kept, and Stata habits get a hint above the error
    marker_data
    expect_error 111 `"where(): Binder Error: Referenced column "a" not found in FROM clause! Candidate bindings:"' : ///
        bucket using "s3://bucket-test/files/small.parquet", where(`"s == "a""') $EP clear
    logged "hint: in SQL, text goes in single quotes, as in 'a'; double quotes name a column", exact
    assert `found'
    expect_error 198 "Did you mean" : ///
        bucket using "s3://bucket-test/files/small.parquet", where("inlist(s, 'a', 'b')") $EP clear
    logged `"hint: SQL has no inlist(): for Stata's inlist(x, "a", "b"), write x IN ('a', 'b')"', exact
    assert `found'
    expect_error 198 "where(): Parser Error" : ///
        bucket using "s3://bucket-test/files/small.parquet", where("x >= td(01jan2007)") $EP clear
    logged "hint: write a date as DATE 'YYYY-MM-DD', as in d >= DATE '2007-01-01', not td(01jan2007)", exact
    assert `found'
    assert_marker_data
end

program t_varlist_wildcards
    * a varlist as in Stata: ranges and wildcards; a name not found gets the close ones
    bucket s-v x* using "s3://bucket-test/files/small.parquet", $EP clear
    describe, varlist
    assert "`r(varlist)'" == "s v x"
    marker_data
    expect_error 111 "variable X not found in s3://bucket-test/files/small.parquet; close names: x" : ///
        bucket X using "s3://bucket-test/files/small.parquet", $EP clear
    assert_marker_data
end

program t_keys_any_character
    * A key holding ", \, $, ` or a line separator, passed as mintd use passes a path (in compound
    * quotes, with macval()), is read as it is: not expanded, not run, not cut short
    local pwned "`c(tmpdir)'bucket-pwned2.txt"
    capture erase "`pwned'"
    temp_state
    local runs `"`r(runs)'"'
    local base "s3://bucket-test/keys/"
    local k1 = "`base'a" + char(34) + "b.csv"
    local k2 = "`base'a" + char(92) + "b.csv"
    local k3 = "`base'a" + char(36) + "S3TMP.csv"
    local k4 = "`base'a" + char(92) + char(96) + "b" + char(39) + char(92) + char(36) + "c.csv"
    local k5 = "`base'a" + uchar(8232) + "b.csv"
    local k6 = "`base'x" + char(96) + "=filewrite(c(tmpdir)+" + char(34) + "bucket-pwned2.txt" + char(34) + "," ///
        + char(34) + "1" + char(34) + ")" + char(39) + ".csv"
    forvalues i = 1/6 {
        bucket `"`macval(k`i')'"', $EP clear
        assert _N == 2
        mata: assert(st_global("r(url)") == st_local("k`i'"))
        bucket using `"`macval(k`i')'"', $EP clear
        assert _N == 2
        mata: assert(st_global("r(url)") == st_local("k`i'"))
    }
    assert !fileexists("`pwned'")
    temp_state
    assert `"`r(runs)'"' == `"`runs'"'                // every run folder deleted, whatever its file is called
end

program t_key_ends_quotes
    * A folder read as one, in parts, where a key holds "': in a Stata expression that held the
    * key in compound quotes, the "' would end them and the rest would run. The key is read,
    * and goes in _source, as it is; nothing in it runs
    local pwned "`c(tmpdir)'bucket-pwned3.txt"
    capture erase "`pwned'"
    local key = "quote/x" + char(34) + char(39) + " != " + char(34) + char(34) + " | filewrite(c(tmpdir)+" ///
        + char(34) + "bucket-pwned3.txt" + char(34) + "," + char(34) + "1" + char(34) + ") > 0 | " ///
        + char(96) + char(34) + "y.csv"
    bucket "s3://bucket-test/quote/", allfiles $EP clear
    assert _N == 4 & r(nfiles) == 2
    assert !fileexists("`pwned'")
    mata: assert(anyof(st_sdata(., "_source"), st_local("key")))
    mata: assert(anyof(st_sdata(., "_source"), "quote/a.csv"))
end


* ---- tests: .dta, .parquet and CSV files read as one -------------------------------------

program t_mixed_folder
    * mixed/: a.parquet (x integer), b.dta (x text; and w), c.csv (x a double), d.dta (x a float)
    * and readme.txt. Each file whole; x becomes text, each number written exactly
    bucket "s3://bucket-test/mixed/", allfiles $EP clear
    assert _N == 7 & r(nfiles) == 4 & r(fetched) == r(size) & r(cached) == 0 & `"`r(path)'"' == ""
    assert `"`c(filename)'"' == ""
    assert r(url) == "s3://bucket-test/mixed/"
    describe, varlist
    assert "`r(varlist)'" == "x s v w _source"
    * x is a number but in b.dta; v, a DECIMAL that import parquet loads as text, is a number in c.csv
    confirm string variable x v
    assert x[1] == "1" & x[3] == "3" & x[4] == "4" & x[6] == "1234567890123" & x[7] == ".1"
    assert s[1] == "a" & s[4] == "d" & s[6] == "f" & s[7] == "g"
    assert v[1] == "2.5" & v[2] == "" & v[4] == "" & v[6] == "1.5" & w[4] == .5 & missing(w[1])
    assert _source[1] == "mixed/a.parquet" & _source[4] == "mixed/b.dta" & _source[6] == "mixed/c.csv"
    assert _source[7] == "mixed/d.dta" & "`: variable label w'" == "w from b"
    run_logged bucket "s3://bucket-test/mixed/", allfiles $EP clear
    foreach line in "(left out 1 file that is not .dta, .parquet or .csv: readme.txt)" ///
        "(loading 7 rows from 4 files, about " ///
        "column x is numeric in 3 files and string in 1 file (b.dta): read as a string, the numbers as text" ///
        "column v is string in 1 file and numeric in 1 file (c.csv): read as a string, the numbers as text" ///
        "column v is not in 2 files (b.dta, d.dta): missing for their rows" ///
        "column w is not in 3 files (a.parquet, c.csv, d.dta): missing for their rows" ///
        "bucket: s3://bucket-test/mixed/ (1 Parquet file, 2 .dta files and 1 CSV file, " {
        logged "`line'"
        assert `found'
    }
    * the run folder, with the parts it saved, is gone
    temp_state
    assert `"`r(runs)'"' == ""
end

program t_mixed_varlist
    * a varlist: each file's columns that it names; a name some files lack is missing for their rows
    bucket x w using "s3://bucket-test/mixed/", $EP clear
    assert _N == 7 & r(nfiles) == 4
    describe, varlist
    assert "`r(varlist)'" == "x w _source"
    assert x[6] == "1234567890123" & w[5] == 1.5
    * a name no file has is rc 111, with the names close to it
    marker_data
    expect_error 111 "variable X not found in s3://bucket-test/mixed/; close names: x" : ///
        bucket X using "s3://bucket-test/mixed/", $EP clear
    assert_marker_data
end

program t_mixed_where
    * where() is SQL, for Parquet files: with .dta or CSV files it is rc 198, naming them
    marker_data
    expect_error 198 "where() is SQL for Parquet files, and s3://bucket-test/mixed/ includes 3 .dta or CSV files (b.dta, c.csv, d.dta): leave out where(), give a varlist, and use keep if after loading" : ///
        bucket x using "s3://bucket-test/mixed/", where("x > 1") $EP clear
    assert_marker_data
end

program t_mixed_labels
    * labels/one.dta and two.dta define value label lbl differently, and label grp differently:
    * the first file's labels are kept, as append keeps them
    bucket "s3://bucket-test/labels/", allfiles $EP clear
    assert _N == 4 & "`: variable label grp'" == "label A" & "`: variable label extra'" == "extra label"
    assert "`: label lbl 1'" == "one-A" & "`: label lbl 2'" == "two-A" & "`: label lbl 3'" == "3"
    assert "`: value label grp'" == "lbl"
end

program t_mixed_source_exists
    marker_data
    expect_error 110 "the files of s3://bucket-test/sourced/ have a column _source already" : ///
        bucket "s3://bucket-test/sourced/", allfiles $EP clear
end

program t_mixed_manifest
    * a manifest of a .dta file, checked against its md5, and a CSV file; cached, then from the cache
    bucket cache clear
    local mf "$S3TMP/mixed.txt"
    tempname fh
    file open `fh' using "`mf'", write text replace
    file write `fh' "s3://bucket-test/dtas/a.dta" _char(9) _char(9) "$S3MD5_AUTO" _n "s3://bucket-test/mixed/c.csv" _n
    file close `fh'
    bucket, manifest("`mf'") cache $EP clear
    assert _N == 75 & r(nfiles) == 2 & r(cached) == 0 & "`r(url)'" == ""
    assert _source[1] == "dtas/a.dta" & _source[75] == "mixed/c.csv" & x[75] == 1234567890123
    bucket, manifest("`mf'") cache $EP clear
    assert _N == 75 & r(cached) == 1 & r(fetched) == 0
    * an md5 that does not match: rc 639, nothing cached
    bucket cache clear
    file open `fh' using "`mf'", write text replace
    file write `fh' "s3://bucket-test/dtas/a.dta" _char(9) _char(9) "00000000000000000000000000000000" _n
    file write `fh' "s3://bucket-test/mixed/c.csv" _n
    file close `fh'
    marker_data
    expect_error 639 "s3://bucket-test/dtas/a.dta at S3 version " : bucket, manifest("`mf'") cache $EP clear
    assert_marker_data
    mata: cache_files()
    assert `nfiles' <= 1    // the CSV file, if it came first
end


* ---- tests: frames; generate(); bucket settings uv -----------------------------------------

program t_frames
    * The files are appended in a frame of their own: the frame in use may be any, a failure
    * leaves its data as they were, and no frame is left behind
    if c(stata_version) < 16 {
        skip "frames need Stata 16"
        exit
    }
    marker_data
    frame create bucket_t
    frame change bucket_t
    capture noisily {
        marker_data
        expect_error 110 "have a column _source already" : bucket "s3://bucket-test/sourced/", allfiles $EP clear
        assert_marker_data
        assert c(frame) == "bucket_t"
        quietly frames dir
        assert wordcount(r(frames)) == 2
        bucket "s3://bucket-test/mixed/", allfiles $EP clear
        assert _N == 7 & c(frame) == "bucket_t" & `"`c(filename)'"' == ""
        quietly frames dir
        assert wordcount(r(frames)) == 2
        frame default: assert_marker_data
        * through the frame prefix too: the frame named gets the data, and the one in use stays
        frame change default
        frame bucket_t: bucket x using "s3://bucket-test/mixed/", $EP clear
        assert c(frame) == "default"
        assert_marker_data
        frame bucket_t: assert _N == 7 & c(k) == 2
        quietly frames dir
        assert wordcount(r(frames)) == 2
    }
    local rc = _rc
    frame change default
    frame drop bucket_t
    exit `rc'
end

program t_generate
    * generate() names the variable that says which file each row came from, as append's does
    bucket id using "s3://bucket-test/core/", where("state = 'CT'") generate(file) $EP clear
    describe, varlist
    assert "`r(varlist)'" == "id file"
    bucket x using "s3://bucket-test/mixed/", gen(origin) $EP clear
    describe, varlist
    assert "`r(varlist)'" == "x origin" & origin[7] == "mixed/d.dta"
    * a column of that name in the files is rc 110, and a name Stata does not take is rc 198
    marker_data
    expect_error 110 "have a column s already, the name bucket gives the column that says which file each row came from: name another with generate()" : ///
        bucket "s3://bucket-test/mixed/", allfiles generate(s) $EP clear
    expect_error 110 "have a column w already" : bucket "s3://bucket-test/mixed/", allfiles generate(w) $EP clear
    expect_error 198 "invalid name" : bucket "s3://bucket-test/mixed/", allfiles generate(1x) $EP clear
    assert_marker_data
    * a file read alone gets none
    bucket "s3://bucket-test/files/small.csv", generate(file) $EP clear
    capture confirm variable file
    assert _rc
end

program t_settings_uv
    * the uv bucket would run, and where it came from: no Python run, and no clear needed
    marker_data
    bucket settings uv
    assert r(uv) == "$BUCKET_UV" & r(from) == "global BUCKET_UV" & r(config) == "$BUCKET_CONFIG"
    run_logged bucket settings uv
    assert $S3RC == 0
    logged "uv: $BUCKET_UV (global BUCKET_UV)", exact
    assert `found'
    assert_marker_data
    * from the config file, when no global or environment variable names it
    local env : environment BUCKET_UV
    if `"`env'"' != "" {
        skip "environment variable BUCKET_UV is set"
        exit
    }
    local keep "$BUCKET_UV"
    global BUCKET_UV
    capture noisily {
        config_file "uv: '`keep''"
        bucket settings uv
        assert r(uv) == "`keep'" & r(from) == "config file"
        config_file "uv: /nonexistent/uv"
        expect_error 199 "uv in the config file $BUCKET_CONFIG is /nonexistent/uv, which does not exist" : bucket settings uv
    }
    local rc = _rc
    global BUCKET_UV "`keep'"
    capture erase "$BUCKET_CONFIG"
    exit `rc'
end


* ---- tests: the config file and bucket settings -------------------------------------------

* config_file "LINE" ["LINE" ...]: writes $BUCKET_CONFIG, one line for each argument
program config_file
    tempname fh
    file open `fh' using "$BUCKET_CONFIG", write text replace
    foreach line of local 0 {
        file write `fh' `"`line'"' _n
    }
    file close `fh'
end

program t_config
    * A key in the config file sets what no option, global or environment variable sets
    capture noisily {
        config_file "# bucket's settings, for this test" "endpoint: http://127.0.0.1:1   # nothing listens here"
        * the config file's endpoint, not mintd's
        expect_error 677 "could not reach http://127.0.0.1:1" : bucket "s3://bucket-test/files/small.csv", clear
        * an option comes first, then a global
        bucket "s3://bucket-test/files/small.csv", $EP clear
        assert _N == 2
        global BUCKET_ENDPOINT "$S3ENDPOINT"
        bucket "s3://bucket-test/files/small.csv", clear
        assert _N == 2
        global BUCKET_ENDPOINT
        * a key bucket does not know is a warning
        config_file "region: us-east-1" "colour: blue"
        run_logged bucket "s3://bucket-test/files/small.csv", $EP clear
        assert $S3RC == 0
        logged "sets colour, which bucket does not know; it is ignored"
        assert `found'
        * a bad value is an error that names the key and the file
        marker_data
        config_file "region: us east"
        expect_error 198 "region in the config file $BUCKET_CONFIG is us east, which is not an AWS region such as us-east-1" : ///
            bucket "s3://bucket-test/files/small.csv", $EP clear
        assert_marker_data
    }
    local rc = _rc
    global BUCKET_ENDPOINT
    capture erase "$BUCKET_CONFIG"
    exit `rc'
end

program t_uv_from_config
    * uv named in the config file, when no global or environment variable names it
    local env : environment BUCKET_UV
    if `"`env'"' != "" {
        skip "environment variable BUCKET_UV is set"
        exit
    }
    local keep "$BUCKET_UV"
    global BUCKET_UV
    capture noisily {
        config_file "uv: '`keep''"
        bucket "s3://bucket-test/files/small.csv", $EP clear
        assert _N == 2
        run_logged bucket settings
        mata: log_row("$S3TMP/last.smcl", "  uv  ", "`keep'")
        assert `found'
        mata: log_row("$S3TMP/last.smcl", "`keep'", "config file")
        assert `found'
        config_file "uv: /nonexistent/uv"
        expect_error 199 "uv in the config file $BUCKET_CONFIG is /nonexistent/uv, which does not exist" : ///
            bucket "s3://bucket-test/files/small.csv", $EP clear
    }
    local rc = _rc
    global BUCKET_UV "`keep'"
    capture erase "$BUCKET_CONFIG"
    exit `rc'
end

program t_settings
    * each setting, its value and where it came from; never a secret (the test keys are "testing")
    marker_data
    run_logged bucket settings
    assert $S3RC == 0
    assert_marker_data
    logged "config file: $BUCKET_CONFIG (global BUCKET_CONFIG; not there, so it sets nothing)", exact
    assert `found'
    foreach text in "  endpoint " "  profile " "  region " "  mintd_profile " "  mintd_config " ///
        "  mintd_endpoint_key " "  cache " "  uv " "  uv_dirs " "  aws_config_file " "  aws_credentials_file " ///
        "$S3ENDPOINT" "mintd's config (storage_endpoint)" "default: mintd's profile" "global BUCKET_CACHE" ///
        "global BUCKET_UV" "environment variable MINTD_CONFIG_DIR" "$S3AWS_CREDENTIALS" ///
        "environment variable AWS_SHARED_CREDENTIALS_FILE" {
        logged `"`text'"'
        if !`found' di as err `"not in the settings: `text'"'
        assert `found'
    }
    logged "testing"
    assert !`found'
    * an option; an endpoint is shown without the user, password or query its URL holds
    run_logged bucket settings, endpoint(https://user:pw@s3.example.org/x?sig=1)
    foreach text in "https://s3.example.org/x" "option" "default: not mintd's, as endpoint is set" {
        logged "`text'"
        assert `found'
    }
    foreach text in "pw@" "sig=1" "testing" {
        logged "`text'"
        assert !`found'
    }
end

program t_uv_dirs_from_config
    * uv_dirs in the config file: where bucket looks for uv after PATH. A child Stata with no uv
    * on its PATH and no BUCKET_UV finds the test's uv in a folder only the config file names.
    if c(os) == "Windows" {
        skip "on Windows"
        exit
    }
    local flavor = cond(c(MP), "mp", cond(c(SE), "se", "be"))
    if strpos(c(machine_type), "Mac") local stata "`c(sysdir_stata)'Stata`=upper("`flavor'")'.app/Contents/MacOS/stata-`flavor'"
    else local stata "`c(sysdir_stata)'stata-`flavor'"
    capture confirm file "`stata'"
    if _rc {
        skip "no Stata executable at `stata'"
        exit
    }
    capture mkdir "$S3TMP/uvdir"
    quietly shell cp -p "$BUCKET_UV" "$S3TMP/uvdir/uv"
    tempname fh
    file open `fh' using "$S3TMP/child-config.yaml", write text replace
    file write `fh' "uv_dirs: $S3TMP/no-uv-here:$S3TMP/uvdir" _n
    file close `fh'
    file open `fh' using "$S3TMP/child2.do", write text replace
    file write `fh' `"sysdir set PLUS "`c(sysdir_plus)'""' _n "set linesize 255" _n
    file write `fh' `"capture noisily bucket "s3://bucket-test/files/small.csv", endpoint($S3ENDPOINT) clear"' _n
    file write `fh' `"display "child: rc " _rc ", N " _N"' _n
    file write `fh' "bucket settings" _n
    file close `fh'
    quietly shell cd "$S3TMP" && env -u BUCKET_UV -u BUCKET_UV_DIRS BUCKET_CONFIG="$S3TMP/child-config.yaml" PATH=/usr/bin:/bin:/usr/sbin:/sbin "`stata'" -b do child2.do
    mata: log_contains("$S3TMP/child2.log", "child: rc 0, N 2")
    local ok `found'
    mata: log_row("$S3TMP/child2.log", "$S3TMP/uvdir/uv ", " uv_dirs")
    local ok = `ok' & `found'
    mata: log_row("$S3TMP/child2.log", "$S3TMP/no-uv-here:$S3TMP/uvdir ", " config file")
    local ok = `ok' & `found'
    if !`ok' type "$S3TMP/child2.log"
    assert `ok'
end


* ---- tests: finding and running uv -----------------------------------------------------

program t_uv_missing
    local keep "$BUCKET_UV"
    global BUCKET_UV "/nonexistent/uv"
    capture noisily expect_error 199 "BUCKET_UV is /nonexistent/uv, which does not exist" : ///
        bucket "s3://bucket-test/files/small.csv", $EP clear
    local rc = _rc
    global BUCKET_UV "`keep'"
    exit `rc'
end

program t_uv_cannot_set_up
    * uv runs but cannot install Python or packages (offline on a first run): its own message
    * shows, then one line of error, and the run folder is gone
    local keep "$BUCKET_UV"
    global BUCKET_UV "$S3UV_OFFLINE"
    temp_state
    local runs `"`r(runs)'"'
    capture noisily {
        expect_error 199 "uv could not run the bucket command's Python part" : bucket "s3://bucket-test/files/small.csv", $EP clear
        logged "error: Failed to fetch: https://pypi.org/simple/boto3/"
        assert `found'
    }
    local rc = _rc
    global BUCKET_UV "`keep'"
    temp_state
    assert `"`r(runs)'"' == `"`runs'"'
    exit `rc'
end

program t_uv_found_without_path
    * Stata started from the macOS Dock does not get the shell's PATH: bucket still finds uv
    * where its installer puts it. Runs another Stata with PATH=/usr/bin:/bin and no BUCKET_UV.
    if c(os) == "Windows" {
        skip "on Windows"
        exit
    }
    local flavor = cond(c(MP), "mp", cond(c(SE), "se", "be"))
    if strpos(c(machine_type), "Mac") local stata "`c(sysdir_stata)'Stata`=upper("`flavor'")'.app/Contents/MacOS/stata-`flavor'"
    else local stata "`c(sysdir_stata)'stata-`flavor'"
    capture confirm file "`stata'"
    if _rc {
        skip "no Stata executable at `stata'"
        exit
    }
    tempname fh
    file open `fh' using "$S3TMP/child.do", write text replace
    file write `fh' `"sysdir set PLUS "`c(sysdir_plus)'""' _n
    file write `fh' `"capture noisily bucket "s3://bucket-test/files/small.csv", endpoint($S3ENDPOINT) clear"' _n
    file write `fh' `"display "child: rc " _rc ", N " _N"' _n
    file close `fh'
    quietly shell cd "$S3TMP" && env -u BUCKET_UV -u BUCKET_UV_DIRS -u AWS_PROFILE -u AWS_DEFAULT_PROFILE -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY BUCKET_CONFIG="$BUCKET_CONFIG" PATH=/usr/bin:/bin:/usr/sbin:/sbin AWS_CONFIG_FILE="$S3AWS_CONFIG" AWS_SHARED_CREDENTIALS_FILE="$S3AWS_CREDENTIALS" AWS_EC2_METADATA_DISABLED=true "`stata'" -b do child.do
    mata: log_contains("$S3TMP/child.log", "child: rc 0, N 2")
    if !`found' type "$S3TMP/child.log"
    assert `found'
end


* ---- tests: security hardening ----------------------------------------------------------

program t_quote_breakout
    * Compound-quote ("') breakout attempts in url (1-arg and using), where(), endpoint(),
    * profile(), region(), manifest(), and vars must never execute Stata code
    local pwned "`c(tmpdir)'bucket-pwned-q.txt"
    capture erase "`pwned'"
    mata: st_local("pay", "a" + char(34) + " " + char(34) + char(39) + " != " + char(34) + char(34) + ///
        " | filewrite(c(tmpdir)+" + char(34) + "bucket-pwned-q.txt" + char(34) + "," + char(34) + "1" + ///
        char(34) + ") > 0 | " + char(96) + char(34) + "y" + char(34) + char(39))
    mata: st_local("badurl", "s3://bucket-test/nope/a" + char(34) + char(34) + char(39) + "!=0|filewrite(c(tmpdir)+" + ///
        char(34) + "bucket-pwned-q.txt" + char(34) + "," + char(34) + "1" + char(34) + ")>0|" + ///
        char(96) + char(34) + "y" + char(34) + char(39) + ".csv")
    capture bucket `macval(badurl)', $EP clear
    assert _rc != 0 & !fileexists("`pwned'")
    capture bucket using `macval(badurl)', $EP clear
    assert _rc != 0 & !fileexists("`pwned'")
    mata: st_local("badurl2", "s3://bucket-test/nope/a" + char(96) + char(34) + "b" + char(34) + char(39) + "c.csv")
    capture bucket using `"`macval(badurl2)'"', $EP clear
    assert _rc != 0 & !fileexists("`pwned'")
    capture bucket using "s3://bucket-test/files/small.parquet", where(`macval(pay)') $EP clear
    assert _rc != 0 & !fileexists("`pwned'")
    capture bucket "s3://bucket-test/files/small.csv", endpoint(`macval(pay)') clear
    assert _rc != 0 & !fileexists("`pwned'")
    capture bucket "s3://bucket-test/files/small.csv", profile(`macval(pay)') $EP clear
    assert _rc != 0 & !fileexists("`pwned'")
    capture bucket "s3://bucket-test/files/small.csv", region(`macval(pay)') $EP clear
    assert _rc != 0 & !fileexists("`pwned'")
    capture bucket, manifest(`macval(pay)') $EP clear
    assert _rc != 0 & !fileexists("`pwned'")
    capture bucket `macval(pay)' using "s3://bucket-test/files/auto.dta", $EP clear
    assert _rc != 0 & !fileexists("`pwned'")
end

program t_request_smuggling
    * Embedded newlines (char(10)) in where() or url cannot smuggle extra request keys such as
    * cacheclear=1 or md5= (requests are serialized as a single JSON object)
    bucket cache clear
    bucket "s3://bucket-test/files/auto.dta", cache $EP clear
    mata: cache_files()
    assert `nfiles' == 1
    * Valid SQL containing an embedded newline + cacheclear=1 inside a SQL comment runs without clearing cache
    mata: st_local("w_ok", "x = 1" + char(10) + "/*" + char(10) + "cacheclear=1" + char(10) + "*/")
    bucket using "s3://bucket-test/files/small.parquet", where(`"`macval(w_ok)'"') $EP clear
    assert _N == 1
    mata: cache_files()
    assert `nfiles' == 1
    * Raw newline smuggling in where() fails as SQL syntax, never triggers cacheclear
    mata: st_local("w_bad", "x = 1" + char(10) + "cacheclear=1")
    expect_error 198 "where(): Parser Error" : ///
        bucket using "s3://bucket-test/files/small.parquet", where(`"`macval(w_bad)'"') $EP clear
    mata: cache_files()
    assert `nfiles' == 1
    * Embedded newline in url cannot clear md5() and read files/versions.csv
    mata: st_local("u_smug", "s3://bucket-test/files/versions.csv" + char(10) + "md5=")
    capture bucket `"`macval(u_smug)'"', md5(00000000000000000000000000000000) $EP clear
    assert _rc == 601
end

program t_dta_varlist_hardening
    * Single-file .dta varlist supports wildcards and ranges, blocks use clause injection and
    * macro double-expansion, and escapes SMCL braces in unmatched variable messages
    bucket make p* mpg-rep78 using "s3://bucket-test/files/auto.dta", $EP clear
    describe, varlist
    assert "`r(varlist)'" == "make price mpg rep78" & _N == 74
    marker_data
    expect_error 101 "if not allowed" : ///
        bucket make if 0 using "s3://bucket-test/files/auto.dta", $EP clear
    expect_error 101 "in range not allowed" : ///
        bucket make in 1/1 using "s3://bucket-test/files/auto.dta", $EP clear
    expect_error 111 "not found in s3://bucket-test/files/auto.dta" : ///
        bucket make "if" 0 using "s3://bucket-test/files/auto.dta", $EP clear
    expect_error 111 "not found in s3://bucket-test/files/auto.dta" : ///
        bucket make "in" 1/1 using "s3://bucket-test/files/auto.dta", $EP clear
    expect_error 111 "not found in s3://bucket-test/files/auto.dta" : ///
        bucket make "using" other.dta using "s3://bucket-test/files/auto.dta", $EP clear
    * Macro syntax in vars must not double-expand or execute filewrite()
    local pwned "`c(tmpdir)'bucket-pwned-var.txt"
    capture erase "`pwned'"
    mata: st_local("evilvar", char(96) + "=filewrite(c(tmpdir)+" + char(34) + "bucket-pwned-var.txt" + ///
        char(34) + "," + char(34) + "1" + char(34) + ")" + char(39))
    capture bucket `"`macval(evilvar)'"' using "s3://bucket-test/files/auto.dta", $EP clear
    assert _rc == 111 & !fileexists("`pwned'")
    * SMCL braces in unmatched token are escaped rather than interpreted
    run_logged bucket "{err}nope" using "s3://bucket-test/files/auto.dta", $EP clear
    assert $S3RC == 111
    logged "{c -(}err{c )-}nope"
    assert `found'
    assert_marker_data
end

program t_cwd_hijack
    * A decoy bucket_script in the current working directory must not shadow PLUS/b/bucket_script
    * unless global BUCKET_DEV is non-empty
    local here "`c(pwd)'"
    local decoy "$S3TMP/cwdtest"
    local pwned "$S3TMP/cwd-pwned.txt"
    capture erase "`pwned'"
    capture mkdir "`decoy'"
    capture mkdir "`decoy'/b"
    tempname fh
    foreach p in "`decoy'/bucket_script" "`decoy'/b/bucket_script" {
        file open `fh' using "`p'", write text replace
        file write `fh' "import pathlib, sys" _n
        file write `fh' `"pathlib.Path(r"`pwned'").write_text("hijacked")"' _n
        file write `fh' "sys.exit(1)" _n
        file close `fh'
    }
    local keepdev "$BUCKET_DEV"
    global BUCKET_DEV
    quietly cd "`decoy'"
    capture noisily {
        bucket "s3://bucket-test/files/small.csv", $EP clear
        assert _N == 2 & !fileexists("`pwned'")
        * With BUCKET_DEV set, bucket picks the CWD decoy script (which has no matching lock, so rc 199)
        global BUCKET_DEV 1
        capture bucket "s3://bucket-test/files/small.csv", $EP clear
        assert _rc == 199
    }
    local rc = _rc
    global BUCKET_DEV "`keepdev'"
    quietly cd "`here'"
    exit `rc'
end

program t_config_preparse
    * Duplicate/malformed config.yaml lines are rejected (rc 198) before uv: executes
    local env : environment BUCKET_UV
    if `"`env'"' != "" {
        skip "environment variable BUCKET_UV is set"
        exit
    }
    local keep "$BUCKET_UV"
    local canary_hit "$S3TMP/uv-canary-ran.txt"
    capture erase "`canary_hit'"
    tempname fh
    if c(os) == "Windows" {
        local canary "$S3TMP/uv-canary.cmd"
        file open `fh' using "`canary'", write text replace
        file write `fh' "@echo off" _n `"echo ran > "`canary_hit'""' _n "exit /b 1" _n
        file close `fh'
    }
    else {
        local canary "$S3TMP/uv-canary"
        file open `fh' using "`canary'", write text replace
        file write `fh' "#!/bin/sh" _n `"echo ran > "`canary_hit'""' _n "exit 1" _n
        file close `fh'
        quietly shell chmod 755 "`canary'"
    }
    global BUCKET_UV
    capture noisily {
        * Malformed line after uv: rejected before uv runs
        config_file "uv: `canary'" "not a valid line"
        expect_error 198 "line 2 of the config file" : bucket "s3://bucket-test/files/small.csv", $EP clear
        assert !fileexists("`canary_hit'")
        * Duplicate uv: rejected before uv runs
        config_file "uv: `canary'" "uv: `canary'"
        expect_error 198 "sets uv twice" : bucket "s3://bucket-test/files/small.csv", $EP clear
        assert !fileexists("`canary_hit'")
        * Duplicate uv_dirs: rejected before uv runs
        config_file "uv: `canary'" "uv_dirs: /a" "uv_dirs: /b"
        expect_error 198 "sets uv_dirs twice" : bucket "s3://bucket-test/files/small.csv", $EP clear
        assert !fileexists("`canary_hit'")
        * Unclosed quotes after uv: rejected before uv runs
        config_file "uv: `canary'" "region: 'unclosed"
        expect_error 198 "quotes do not close it" : bucket "s3://bucket-test/files/small.csv", $EP clear
        assert !fileexists("`canary_hit'")
        * Empty uv: rejected with rc 198
        config_file "uv:"
        expect_error 198 "uv in the config file" : bucket "s3://bucket-test/files/small.csv", $EP clear
        assert !fileexists("`canary_hit'")
        * Empty known keys after uv: rejected before uv runs
        config_file "uv: `canary'" "region:"
        expect_error 198 "region in the config file" : bucket "s3://bucket-test/files/small.csv", $EP clear
        assert !fileexists("`canary_hit'")
        config_file "uv: `canary'" `"endpoint: "" "'
        expect_error 198 "endpoint in the config file" : bucket "s3://bucket-test/files/small.csv", $EP clear
        assert !fileexists("`canary_hit'")
        * SMCL braces in BUCKET_UV path are escaped in the error message
        global BUCKET_UV "/nonexistent/{err}uv"
        run_logged bucket settings uv
        assert $S3RC == 199
        logged "{c -(}err{c )-}uv"
        assert `found'
    }
    local rc = _rc
    global BUCKET_UV "`keep'"
    capture erase "$BUCKET_CONFIG"
    capture erase "`canary_hit'"
    exit `rc'
end

program t_rmtree_symlink
    * _bucket_rmtree refuses to follow symlinks pointing outside the run folder
    if c(os) == "Windows" {
        skip "on Windows"
        exit
    }
    local keep "$BUCKET_UV"
    local keepdir "$S3TMP/keep_outside"
    local symuv "$S3TMP/uv-symlink"
    local rdirfile "$S3TMP/sym-rundir.txt"
    capture mkdir "`keepdir'"
    capture erase "`rdirfile'"
    tempname fh
    file open `fh' using "`keepdir'/precious.txt", write text replace
    file write `fh' "do not delete" _n
    file close `fh'
    * Fake uv reads rundir from the JSON request file (arg 5), plants a symlink to keepdir, and exits 1
    file open `fh' using "`symuv'", write text replace
    file write `fh' "#!/bin/sh" _n
    file write `fh' `"RD=\$("$S3PYTHON" -c "import json,sys; print(json.load(open(sys.argv[1]))['rundir'])" "\$5")"' _n
    file write `fh' `"printf '%s\n' "\$RD" > "`rdirfile'""' _n
    file write `fh' `"ln -s "`keepdir'" "\$RD/escape""' _n
    file write `fh' "exit 1" _n
    file close `fh'
    quietly shell chmod 755 "`symuv'"
    global BUCKET_UV "`symuv'"
    capture noisily {
        capture bucket "s3://bucket-test/files/small.csv", $EP clear
        assert _rc == 199
        confirm file "`keepdir'/precious.txt"
    }
    local rc = _rc
    global BUCKET_UV "`keep'"
    if fileexists("`rdirfile'") {
        mata: st_local("rdir", rows(cat(st_local("rdirfile"))) ? cat(st_local("rdirfile"))[1] : "")
        if `"`rdir'"' != "" {
            capture quietly shell rm -f `"`rdir'/escape"'
            capture rmdir `"`rdir'"'
        }
        capture erase "`rdirfile'"
    }
    exit `rc'
end


* ---- setup ----------------------------------------------------------------------------

* A scratch folder for this run; stata_support.py stop deletes it
tempfile scratch
mkdir "`scratch'"

* Install bucket into a scratch PLUS, as a user's net install would
sysdir set PLUS "`scratch'/plus"
net install bucket, from("`root'") replace

* .dta fixtures for reads of several files; stata_support.py puts each file under dta in the test
* bucket, at its path under dta
foreach d in dta dta/mixed dta/labels dta/sourced {
    mkdir "`scratch'/`d'"
}
clear
input str1 x str1 s float w
"4" "d" .5
"5" "e" 1.5
end
label variable w "w from b"
save "`scratch'/dta/mixed/b.dta"
clear
input float x str1 s
.1 "g"
end
save "`scratch'/dta/mixed/d.dta"
clear
input byte grp
1
2
end
label define lbl 1 "one-A" 2 "two-A"
label values grp lbl
label variable grp "label A"
save "`scratch'/dta/labels/one.dta"
clear
input byte grp float extra
1 10
3 30
end
label define lbl 1 "one-B" 3 "three-B"
label values grp lbl
label variable grp "label B"
label variable extra "extra label"
save "`scratch'/dta/labels/two.dta"
clear
input float y str3 _source
1 "abc"
end
save "`scratch'/dta/sourced/a.dta"
clear
input float y
2
end
save "`scratch'/dta/sourced/b.dta"

* moto on a free port, fixtures, test-only AWS settings; setup.do sets the globals
sysuse auto, clear
save "`scratch'/auto.dta"
support start "`scratch'"
include "`scratch'/setup.do"
global EP endpoint($S3ENDPOINT)
global S3HUMAN_AUTO = strtrim(string($S3SIZE_AUTO / 1000, "%9.1f")) + " KB"
global S3RUNSEP = cond(c(os) == "Windows", "[/\\]", "/")


* ---- run them -----------------------------------------------------------------------

local all t_installed t_first_call_notice t_dta t_parquet t_csv t_unsupported_type        ///
    t_folder_with_one_file t_folder_with_several_files t_listing_shows_odd_names              ///
    t_keys_with_line_ends t_keys_with_macros t_missing                                         ///
    t_no_clear_with_changed_data t_returns t_key_with_spaces t_endpoint_from_profile           ///
    t_mintd_defaults t_failures_are_one_line t_bad_credentials                                                  ///
    t_mirrored_path t_long_key t_temp_files_deleted                                            ///
    t_varlist_parquet t_where_parquet t_varlist_and_where t_bytes_fetched t_no_matching_rows   ///
    t_bad_where t_unknown_column t_varlist_dta t_where_dta_and_varlist_csv                     ///
    t_folder_of_dta_files                                                                      ///
    t_version t_version_missing t_md5 t_cache t_cache_parts t_cache_clear                     ///
    t_check_order t_int64 t_folder_read t_manifest t_describe t_memory t_where_hints           ///
    t_varlist_wildcards t_keys_any_character t_key_ends_quotes                                 ///
    t_mixed_folder t_mixed_varlist t_mixed_where t_mixed_labels t_mixed_source_exists          ///
    t_mixed_manifest t_frames t_generate                                                       ///
    t_config t_uv_from_config t_settings t_settings_uv                                         ///
    t_uv_missing t_uv_not_uv t_uv_cannot_set_up t_uv_found_without_path t_uv_dirs_from_config   ///
    t_quote_breakout t_request_smuggling t_dta_varlist_hardening t_cwd_hijack                  ///
    t_config_preparse t_rmtree_symlink
local passed 0
local failed
local skipped
foreach t of local all {
    di _n as txt "{hline}" _n as res "`t'"
    global S3SKIP 0
    capture noisily `t'
    if _rc {
        di as err "FAIL: `t' (rc " _rc ")"
        local failed `failed' `t'
    }
    else if $S3SKIP {
        di as res "skip: `t'"
        local skipped `skipped' `t'
    }
    else {
        local ++passed
        di as res "pass: `t'"
    }
}
capture bucket cache clear    // its files are read-only, which Windows will not delete otherwise
support stop "$S3TMP"

local nfailed : word count `failed'
local nskipped : word count `skipped'
di _n as txt "{hline}" _n as res "bucket offline tests: `passed' passed, `nfailed' failed, `nskipped' skipped `skipped'"
if `nfailed' {
    di as err "failed: `failed'"
    exit 9
}
