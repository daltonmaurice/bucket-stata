* Live tests for bucket against real files in a Wasabi bucket. PUBLIC files only: never point
* this at labonly, licensed or private data, since it prints data.
* Run from this folder:   cd tests && stata-mp -b do live.do      (writes live.log)
* Needs uv and the AWS profile mintd uses ([mintd]). Uses bucket from the parent folder
* through the ado-path, not an installed copy. Unix only (the bad-keys check writes a
* shell script).
*
* This file names no bucket or file: every path, varlist and where() comes from an environment
* variable (or a global of the same name), listed in README.md in this folder. A part whose
* variables are not set is skipped, with a line naming them.

version 14
clear all
set more off
set linesize 200

local tests "`c(pwd)'"
quietly cd ..
local root "`c(pwd)'"
quietly cd "`tests'"
adopath ++ "`root'"

global W endpoint(https://s3.wasabisys.com) profile(mintd)
* A config file that is not there, so that the user's own config file changes nothing here
tempfile noconfig
global BUCKET_CONFIG "`noconfig'"
tempname fh
global LIVE_SKIPPED

* live_need OK "PART" NAME...: sets local OK to 1 if every NAME is set, as a global or else as an
* environment variable (copied to the global); else to 0, saying which are missing
capture program drop live_need
program live_need
    gettoken ok rest : 0
    gettoken part names : rest
    local missing
    foreach name of local names {
        if `"${`name'}"' == "" {
            local value : environment `name'
            global `name' `"`value'"'
        }
        if `"${`name'}"' == "" local missing `missing' `name'
    }
    if "`missing'" == "" {
        c_local `ok' 1
        exit
    }
    di as txt "(skipped `part': `missing' not set; see README.md in this folder)"
    global LIVE_SKIPPED `"$LIVE_SKIPPED (`part')"'
    c_local `ok' 0
end

live_need fileok "a Parquet file" BUCKET_LIVE_FILE BUCKET_LIVE_FILE_VARS BUCKET_LIVE_FILE_WHERE
live_need dtaok "a .dta file" BUCKET_LIVE_DTA BUCKET_LIVE_DTA_MD5 BUCKET_LIVE_DTA_VARS
live_need fewok "a few Parquet files" BUCKET_LIVE_FEW
live_need largeok "large Parquet files" BUCKET_LIVE_LARGE BUCKET_LIVE_VARS BUCKET_LIVE_WHERE
live_need dtasok ".dta files as one" BUCKET_LIVE_DTAS BUCKET_LIVE_DTA BUCKET_LIVE_DTA_MD5 BUCKET_LIVE_DTA_VARS

if `fileok' {
    * ---- a Parquet file (BUCKET_LIVE_FILE): whole (phase 1), in part (phase 1b) ----
    bucket "$BUCKET_LIVE_FILE", $W clear
    return list
    assert r(fetched) == r(size) & "`r(version_id)'" != "" & _N > 0
    local fileN = _N
    local fileK = c(k)
    * No profile() or endpoint(): mintd's own settings ([mintd] profile, its storage_endpoint)
    bucket "$BUCKET_LIVE_FILE", clear
    assert _N == `fileN'
    * some columns, all rows
    bucket $BUCKET_LIVE_FILE_VARS using "$BUCKET_LIVE_FILE", $W clear
    return list
    assert _N == `fileN' & r(fetched) < r(size)
    describe, short
    * the same columns, only the rows BUCKET_LIVE_FILE_WHERE keeps; then with mintd's settings
    bucket $BUCKET_LIVE_FILE_VARS using "$BUCKET_LIVE_FILE", where(`"$BUCKET_LIVE_FILE_WHERE"') $W clear
    local whereN = _N
    assert `whereN' < `fileN' & `whereN' > 0
    describe, short
    bucket $BUCKET_LIVE_FILE_VARS using "$BUCKET_LIVE_FILE", where(`"$BUCKET_LIVE_FILE_WHERE"') clear
    assert _N == `whereN'
    * where() alone: every column of those rows
    bucket using "$BUCKET_LIVE_FILE", where(`"$BUCKET_LIVE_FILE_WHERE"') $W clear
    assert _N == `whereN' & c(k) == `fileK'
    * no rows match: an empty dataset with the columns
    bucket $BUCKET_LIVE_FILE_VARS using "$BUCKET_LIVE_FILE", where("1 = 0") $W clear
    assert _N == 0
    describe
    * a bad where() and an unknown column
    rcof `"noisily bucket using "$BUCKET_LIVE_FILE", where("1 >") $W clear"' == 198
    rcof `"noisily bucket nope using "$BUCKET_LIVE_FILE", $W clear"' == 111
    * describe: columns, types, rows and size from the footer alone (0.4.0)
    bucket describe using "$BUCKET_LIVE_FILE", $W
    assert r(N) == `fileN' & r(k) == `fileK' & r(fetched) < r(size)
    * part of a file, cached by version, varlist and where()
    tempfile cachedir2
    global BUCKET_CACHE "`cachedir2'"
    bucket $BUCKET_LIVE_FILE_VARS using "$BUCKET_LIVE_FILE", where(`"$BUCKET_LIVE_FILE_WHERE"') cache $W clear
    assert r(cached) == 0
    local n = _N
    bucket $BUCKET_LIVE_FILE_VARS using "$BUCKET_LIVE_FILE", where(`"$BUCKET_LIVE_FILE_WHERE"') cache $W clear
    assert r(cached) == 1 & r(fetched) == 0 & _N == `n'
    bucket cache clear
    global BUCKET_CACHE
    mata: (void) _rmdir(st_local("cachedir2"))
}

if `dtaok' {
    * ---- a .dta file (BUCKET_LIVE_DTA): whole (phase 1), some columns ----
    bucket "$BUCKET_LIVE_DTA", $W clear
    local dtaversion "`r(version_id)'"
    di c(filename)
    describe, short
    assert _N > 0 & "`dtaversion'" != ""
    local dtaN = _N
    bucket $BUCKET_LIVE_DTA_VARS using "$BUCKET_LIVE_DTA", $W clear
    describe, short

    * ---- a pinned version, an md5 check and the cache (phase 1c) ----
    * The S3 version just read, and its md5 (BUCKET_LIVE_DTA_MD5; it was uploaded in one part, so
    * its ETag is its md5). A scratch cache folder, so this never clears the user's own cache.
    tempfile cachedir
    global BUCKET_CACHE "`cachedir'"
    bucket "$BUCKET_LIVE_DTA", version(`dtaversion') md5($BUCKET_LIVE_DTA_MD5) cache $W clear
    return list
    assert r(cached) == 0 & r(fetched) == r(size) & "`r(version_id)'" == "`dtaversion'" & _N == `dtaN'
    local path `"`r(path)'"'
    confirm file `"`path'"'
    bucket "$BUCKET_LIVE_DTA", version(`dtaversion') md5($BUCKET_LIVE_DTA_MD5) cache $W clear
    return list
    assert r(cached) == 1 & r(fetched) == 0 & `"`r(path)'"' == `"`path'"' & _N == `dtaN'
    * a version that is not there, and an md5 that does not match
    rcof `"noisily bucket "$BUCKET_LIVE_DTA", version(001794322702037728778-XXXXXXXXXX) $W clear"' == 601
    rcof `"noisily bucket "$BUCKET_LIVE_DTA", md5(00000000000000000000000000000000) $W clear"' == 639
    bucket cache clear
    capture confirm file `"`path'"'
    assert _rc
    global BUCKET_CACHE
    mata: (void) _rmdir(st_local("cachedir"))

    * ---- failures ----
    * the file's folder, and its bucket's name
    local dtadir = substr(`"$BUCKET_LIVE_DTA"', 1, strrpos(`"$BUCKET_LIVE_DTA"', "/"))
    mata: st_local("dtabucket", tokens(substr(st_global("BUCKET_LIVE_DTA"), 6, .), "/")[1])
    rcof `"noisily bucket "`dtadir'no-such-file.dta", $W clear"' == 601
    rcof `"noisily bucket "s3://`dtabucket'-no-such-bucket/x.dta", $W clear"' == 601
    rcof `"noisily bucket "$BUCKET_LIVE_DTA", endpoint(https://s3.wasabisys.com) profile(no-such-profile) clear"' == 672
    * Bad keys: uv run with credentials Wasabi does not know, in place of the default chain
    tempfile badkeys
    mata: f = fopen(st_local("badkeys"), "w"); fput(f, "#!/bin/sh"); ///
        fput(f, "export AWS_ACCESS_KEY_ID=AKIAINVALIDINVALID00 AWS_SECRET_ACCESS_KEY=wrong"); ///
        fput(f, "export PATH=" + char(34) + char(36) + "HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:" + char(36) + "PATH" + char(34)); ///
        fput(f, "exec uv " + char(34) + char(36) + "@" + char(34)); fclose(f)
    quietly shell chmod +x "`badkeys'"
    global BUCKET_UV "`badkeys'"
    rcof `"noisily bucket "$BUCKET_LIVE_DTA", endpoint(https://s3.wasabisys.com) clear"' == 672
    rcof `"noisily bucket "`dtadir'", endpoint(https://s3.wasabisys.com) clear"' == 672
    global BUCKET_UV
}

if `fewok' {
    * ---- a few small Parquet files as one (BUCKET_LIVE_FEW, 0.4.0) ----
    * The folder: listed, nothing loaded
    clear
    rcof `"noisily bucket "$BUCKET_LIVE_FEW", $W"' == 198
    * whole, as one dataset
    bucket "$BUCKET_LIVE_FEW", allfiles $W clear
    assert r(nfiles) >= 2 & r(fetched) == r(size) & r(cached) == 0
    local fewn = r(nfiles)
    tab _source
    levelsof _source, local(fewkeys)
    unab fewvars : _all
    gettoken fewv1 : fewvars
    * one column of them (the first file's first)
    bucket `fewv1' using "$BUCKET_LIVE_FEW", $W clear
    assert r(nfiles) == `fewn' & r(fetched) < r(size) & _N > 0
    * The same files through a manifest, the first pinned to its S3 version
    mata: st_local("fewroot", "s3://" + tokens(substr(st_global("BUCKET_LIVE_FEW"), 6, .), "/")[1] + "/")
    gettoken k1 others : fewkeys
    bucket "`fewroot'`k1'", $W clear
    local k1version `"`r(version_id)'"'
    tempfile manifest
    file open `fh' using "`manifest'", write text replace
    file write `fh' "# the files of BUCKET_LIVE_FEW" _n "`fewroot'`k1'" _char(9) "`k1version'" _n
    foreach k of local others {
        file write `fh' "`fewroot'`k'" _n
    }
    file close `fh'
    bucket `fewv1', manifest("`manifest'") $W clear
    assert r(nfiles) == `: word count `fewkeys'' & "`r(url)'" == ""
}

if `largeok' {
    * ---- large Parquet files (BUCKET_LIVE_LARGE, 0.4.0) ----
    * A folder is listed for describe; all its files read in part, in one query, timed; then one
    * of them described from its footer
    rcof `"noisily bucket describe using "$BUCKET_LIVE_LARGE", $W"' == 198
    timer clear 1
    timer on 1
    bucket $BUCKET_LIVE_VARS using "$BUCKET_LIVE_LARGE", where(`"$BUCKET_LIVE_WHERE"') $W clear
    timer off 1
    local nfiles = r(nfiles)
    local fetched = r(fetched)
    local size = r(size)
    quietly timer list 1
    di as res "large files, in part: `nfiles' files, fetched " %15.0fc `fetched' " of " %15.0fc `size' " bytes in " %6.1f r(t1) " s, " %12.0fc _N " rows"
    assert `nfiles' > 1 & `fetched' < `size' / 2
    tab _source
    mata: st_local("first", "s3://" + tokens(substr(st_global("BUCKET_LIVE_LARGE"), 6, .), "/")[1] + "/" + st_sdata(1, "_source"))
    bucket describe using "`first'", $W
    assert r(N) > 0 & r(k) > 0 & r(fetched) < r(size) / 100
}

if `dtasok' {
    * ---- .dta files read as one (BUCKET_LIVE_DTAS, 0.4.0, round 2) ----
    * The folder: listed, nothing loaded
    rcof `"noisily bucket "$BUCKET_LIVE_DTAS", $W clear"' == 198
    * Its small .dta files, whole, into a scratch cache, and appended (in a frame in Stata 16 or
    * newer, 0.5.0): no one file was loaded, so r(path) and c(filename) are empty
    tempfile cachedir3
    global BUCKET_CACHE "`cachedir3'"
    bucket "$BUCKET_LIVE_DTAS", allfiles cache $W clear
    return list
    assert r(nfiles) > 1 & r(fetched) == r(size) & r(cached) == 0 & `"`r(path)'"' == "" & `"`c(filename)'"' == ""
    local dtasn = r(nfiles)
    describe, short
    tab _source
    levelsof _source, local(keys)
    * Read again: each file from the cache, timed
    timer clear 2
    timer on 2
    bucket "$BUCKET_LIVE_DTAS", allfiles cache $W clear
    timer off 2
    assert r(nfiles) == `dtasn' & r(cached) == 1 & r(fetched) == 0
    quietly timer list 2
    di as res "`dtasn' .dta files, from the cache: " %6.1f r(t2) " s"
    * A varlist on the same folder: each file from the cache too
    bucket $BUCKET_LIVE_DTA_VARS using "$BUCKET_LIVE_DTAS", cache $W clear
    assert r(nfiles) == `dtasn' & r(cached) == 1 & r(fetched) == 0
    describe
    * Three files through a manifest: BUCKET_LIVE_DTA, pinned to its S3 version and md5, and two
    * other files of the folder, all from the cache, with the column that says which file each
    * row came from named by generate()
    mata: st_local("root", "s3://" + tokens(substr(st_global("BUCKET_LIVE_DTAS"), 6, .), "/")[1] + "/")
    local k1
    local k2
    foreach k of local keys {
        if `"`root'`k'"' == `"$BUCKET_LIVE_DTA"' continue
        if `"`k1'"' == "" local k1 `"`k'"'
        else if `"`k2'"' == "" local k2 `"`k'"'
    }
    assert `"`k2'"' != ""
    tempfile manifest3
    file open `fh' using "`manifest3'", write text replace
    file write `fh' "$BUCKET_LIVE_DTA" _char(9) "`dtaversion'" _char(9) "$BUCKET_LIVE_DTA_MD5" _n "`root'`k1'" _n "`root'`k2'" _n
    file close `fh'
    bucket, manifest("`manifest3'") generate(file) cache $W clear
    assert r(nfiles) == 3 & r(cached) == 1 & r(fetched) == 0
    tab file
    * where() is SQL, for Parquet files: on a folder of .dta files it is rc 198
    rcof `"noisily bucket $BUCKET_LIVE_DTA_VARS using "$BUCKET_LIVE_DTAS", where("1 = 1") $W clear"' == 198
    bucket cache clear
    global BUCKET_CACHE
    mata: (void) _rmdir(st_local("cachedir3"))
}

* ---- bucket settings, and the config file ----
bucket settings
bucket settings uv
assert "`r(uv)'" != "" & "`r(from)'" != ""
if `fileok' {
    * an endpoint and a profile in a config file, and no options
    tempfile config
    file open `fh' using "`config'", write text replace
    file write `fh' "# a config file for live.do" _n "endpoint: https://s3.wasabisys.com" _n "profile: mintd" _n
    file close `fh'
    global BUCKET_CONFIG "`config'"
    bucket settings
    bucket "$BUCKET_LIVE_FILE", clear
    assert _N == `fileN'
    global BUCKET_CONFIG "`noconfig'"
    erase "`config'"
}

* nothing left in the temp folder by this session (its run folders are named bucket-St<pid>.<n>)
tempfile probe
mata: st_local("mine", substr(pathbasename(st_local("probe")), 1, strpos(pathbasename(st_local("probe")), ".")))
local runs : dir "`c(tmpdir)'" dirs "bucket-`mine'*"
assert `"`runs'"' == ""

if `"$LIVE_SKIPPED"' == "" di as res "bucket live tests: all passed"
else di as res "bucket live tests: all that ran passed; skipped:$LIVE_SKIPPED"
