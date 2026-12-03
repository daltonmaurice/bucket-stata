*! version 0.5.1  02dec2026
*! bucket: read a file, part of a Parquet file, or several files as one, from an S3 or
*! S3-compatible bucket. The S3 work is done by bucket_script, a Python script that uv runs; see help bucket.
program bucket, rclass
    version 14
    syntax [anything(name=target)] [using/] [, where(string asis) endpoint(string) ///
        profile(string) region(string) version(string) md5(string) manifest(string) allfiles ///
        GENerate(name) cache clear]

    * bucket "s3://...", bucket [varlist] using "s3://...", bucket [varlist], manifest(FILE),
    * bucket describe using "s3://...", bucket cache clear, bucket settings, or bucket settings
    * uv. The path, the varlist and the options are only ever used with macval() or through
    * Mata: Stata would otherwise expand a macro reference an S3 key holds (` or $), and `=...'
    * would run.
    local usingform = `"`macval(using)'"' != ""
    local describe 0
    local cacheclear 0
    local settings 0
    local settingsuv 0
    local url
    local vars
    if `"`macval(manifest)'"' != "" {
        if `usingform' {
            di as err "give either manifest() or a path after using, not both"
            exit 198
        }
        local vars `"`macval(target)'"'
        mata: st_local("manifest", _bucket_fullpath(st_local("manifest")))
    }
    else if `usingform' {
        local url `"`macval(using)'"'
        local vars `"`macval(target)'"'
        if `"`macval(vars)'"' == "describe" {
            local describe 1
            local vars
        }
    }
    else if `"`macval(target)'"' == "cache clear" local cacheclear 1
    else if `"`macval(target)'"' == "settings" local settings 1
    else if `"`macval(target)'"' == "settings uv" local settingsuv 1
    else {
        gettoken url rest : target
        if `"`macval(url)'"' == "" | `"`macval(rest)'"' != "" {
            di as err "give one s3://BUCKET/KEY path, in quotes if it contains spaces"
            exit 198
        }
    }
    * As use does, before anything else: changed data in memory need clear, even offline
    if !`describe' & !`cacheclear' & !`settings' & !`settingsuv' & "`clear'" == "" & c(changed) error 4

    * The options, as the links for a folder's files repeat them (not md5(), which is one file's)
    local opts
    foreach opt in where endpoint profile region generate {
        if `"`macval(`opt')'"' != "" local opts `"`macval(opts)' `opt'(`macval(`opt')')"'
    }
    foreach opt in allfiles cache clear {
        if "``opt''" != "" local opts `"`macval(opts)' `opt'"'
    }
    local cache = "`cache'" != ""
    local allfiles = "`allfiles'" != ""

    * The settings: bucket_script takes each from an option, a Stata global BUCKET_<KEY> (passed on
    * here as g_<key>), an environment variable, the config file or its default. The ado finds the
    * config file, and uv (with uv_dirs), itself, as it needs uv to run bucket_script.
    foreach key in endpoint profile region mintd_profile mintd_config mintd_endpoint_key cache ///
        aws_config_file aws_credentials_file {
        mata: st_local("g_`key'", st_global("BUCKET_" + strupper("`key'")))
    }
    local home : environment `=cond(c(os) == "Windows", "USERPROFILE", "HOME")'
    _bucket_configfile `"`macval(home)'"'
    local config `"`r(path)'"'
    local configfrom `"`r(from)'"'

    * Whether a Parquet reader is installed
    local reader
    capture which import_parquet
    if !_rc local reader import parquet using
    else {
        capture which pq
        if !_rc local reader pq use using
    }
    local parquet_ok = "`reader'" != ""

    _bucket_uv `"`macval(config)'"' `"`macval(home)'"'
    local uv `"`r(uv)'"'
    local uvfrom `"`r(from)'"'
    local uvdirs `"`r(dirs)'"'
    local uvdirsfrom `"`r(dirsfrom)'"'
    if `settingsuv' {
        * The uv bucket runs its Python part with, and where it came from, with no Python run:
        * for other commands that run a Python part with uv, such as mintd use
        mata: printf("{txt}uv: %s (%s)\n", st_local("uv"), st_local("uvfrom"))
        return local uv `"`macval(uv)'"'
        return local from `"`uvfrom'"'
        return local config `"`macval(config)'"'
        exit
    }
    capture findfile bucket_script
    if _rc {
        di as err "bucket_script is missing from the ado-path: reinstall the bucket command with {bf:net install bucket, replace}"
        exit 601
    }
    local script `"`r(fn)'"'

    * The result and stderr files, made here, empty, before anything else can make them: in a
    * temp folder others can write to (/tmp on Linux), a file another user made first under the
    * same name would otherwise be run as the result. Then the run folder,
    * <c(tmpdir)>/bucket-<run id>: the file goes in it, as <bucket>/<key>
    tempfile request result stderr
    mata: _bucket_claim((st_local("result"), st_local("stderr")))
    mata: st_local("rundir", _bucket_rundir())
    mata: _bucket_request(st_local("request"), tokens("url usingform vars where endpoint profile region " ///
        + "version md5 manifest allfiles generate describe cache cacheclear settings opts rundir parquet_ok " ///
        + "config configfrom uv uvfrom uvdirs uvdirsfrom g_endpoint g_profile g_region g_mintd_profile " ///
        + "g_mintd_config g_mintd_endpoint_key g_cache g_aws_config_file g_aws_credentials_file"))

    * A note while uv sets up Python and packages for this lock file, the first time
    mata: st_local("marker", _bucket_marker(st_local("script")))
    mata: st_local("firstrun", strofreal(!fileexists(st_local("marker"))))
    if `firstrun' {
        di as txt "(the bucket command runs its Python part with uv; a first run on this computer installs Python and packages, which can take a minute)"
    }
    if c(os) == "Windows" {
        quietly shell ""`uv'" run --locked --script "`script'" "`request'" "`result'" > "`stderr'" 2>&1"
    }
    else {
        quietly shell "`uv'" run --locked --script "`script'" "`request'" "`result'" > "`stderr'" 2>&1
    }

    * Run only a result bucket_script wrote whole: it ends with its last line
    mata: st_local("written", strofreal(_bucket_written(st_local("result"))))
    if !`written' {
        mata: _bucket_rmtree(st_local("rundir"))
        mata: st_local("said", strofreal(_bucket_filled(st_local("stderr"))))
        if `said' {
            capture noisily type `"`stderr'"'
            di as err "uv could not run the bucket command's Python part (uv's messages are above); a first run needs the internet to install Python and packages"
        }
        else {
            mata: errprintf("%s ran but printed nothing, and did not run the bucket command's Python part: check that it is uv, or set global BUCKET_UV to the path of uv\n", st_local("uv"))
        }
        exit 199
    }
    if `firstrun' mata: _bucket_touch(st_local("marker"))
    quietly include `"`result'"'
    if `s3rc' {
        mata: _bucket_rmtree(st_local("rundir"))
        forvalues i = 1/`s3nlines' {
            mata: printf("{txt}%s\n", st_local("s3line`i'"))
        }
        mata: errprintf("%s\n", st_local("s3msg"))
        exit `s3rc'
    }
    forvalues i = 1/`s3nlines' {
        mata: printf("{txt}%s\n", st_local("s3line`i'"))
    }
    if `cacheclear' | `s3settings' {
        mata: _bucket_rmtree(st_local("rundir"))
        if `"`macval(s3summary)'"' != "" mata: printf("{txt}%s\n", st_local("s3summary"))
        exit
    }
    if `s3describe' {
        mata: _bucket_rmtree(st_local("rundir"))
        mata: printf("{txt}%s\n", st_local("s3summary"))
        return local url `"`macval(s3url)'"'
        return scalar size = `s3size'
        return scalar fetched = `s3fetched'
        return local version_id `"`macval(s3version)'"'
        return scalar N = `s3nobs'
        return scalar k = `s3k'
        return local varlist `"`macval(s3varlist)'"'
        exit
    }

    * Load the file (from the run folder, or the cache), then delete the run folder whatever happened.
    * The values that hold an S3 key or version are used with macval(): Stata would otherwise expand
    * a macro reference they hold, and `=...' would run (a key such as x`=filewrite(...)'.csv). The
    * local file's name never holds ` or $ (bucket_script changes them), as import delimited, an
    * ado-file, expands its file name again.
    if `"`macval(s3loading)'"' != "" mata: printf("{txt}%s\n", st_local("s3loading"))
    if `s3nparts' {
        * Several files, some of them .dta or CSV files: loaded one by one and appended. If that
        * fails, the data in memory are as they were, never a part. In Stata 16 or newer the
        * files are appended in a frame of their own, which then takes the current frame's
        * place and name, so the data in memory are never copied, and c(filename) is empty
        * (it would otherwise name a file in the run folder, deleted below). Before Stata 16 the
        * data in memory are preserved, if there are any.
        if c(stata_version) >= 16 {
            tempname assembly
            frame create `assembly'
            capture noisily frame `assembly': _bucket_parts, result(`"`result'"') reader(`reader')
            local rc = _rc
            if `rc' frame drop `assembly'
            else {
                local current = c(frame)
                frame change `assembly'
                frame drop `current'
                frame rename `assembly' `current'
            }
        }
        else {
            local preserved = c(k) > 0
            if `preserved' preserve
            capture noisily _bucket_parts, result(`"`result'"') reader(`reader')
            local rc = _rc
            if `rc' & `preserved' restore
            else if `rc' clear
            else if `preserved' restore, not
        }
    }
    else {
        if "`s3ext'" == ".dta" & `"`macval(vars)'"' != "" local load use `macval(vars)' using
        else if "`s3ext'" == ".dta" local load use
        else if "`s3ext'" == ".csv" local load import delimited using
        else local load `reader'
        capture noisily `load' `"`macval(s3dest)'"', clear
        local rc = _rc
        if `rc' == 3598 & "`s3ext'" == ".parquet" local rc 909    // how import parquet says memory ran out
        if !`rc' & `s3emptyrow' quietly drop in 1    // the missing row that stands in for no rows
    }
    mata: _bucket_rmtree(st_local("rundir"))
    if `rc' == 909 {
        if "`s3rows'" != "" local what = strtrim(string(`s3rows', "%20.0fc")) + " rows (about `s3memory')"
        else local what the data
        di as err "not enough memory to load `what': read fewer columns or rows (a varlist, or where() for a Parquet file), or raise the limit with set max_memory"
        exit 909
    }
    if `rc' exit `rc'

    mata: printf("{txt}%s\n", st_local("s3summary"))
    return local url `"`macval(s3url)'"'
    return scalar size = `s3size'
    return scalar fetched = `s3fetched'
    return local version_id `"`macval(s3version)'"'
    return local path `"`macval(s3path)'"'
    return scalar cached = `s3cached'
    return scalar nfiles = `s3nfiles'
end


* uv: global or environment variable BUCKET_UV, else uv in the config file; else uv on PATH;
* else in the folders of uv_dirs (global or environment variable BUCKET_UV_DIRS, or the config
* file), which are by default where uv's installers put it: Stata started from the macOS Dock
* does not see the shell's PATH. Returns r(uv) and r(from), and r(dirs) and r(dirsfrom).
program _bucket_uv, rclass
    args config home
    local exe = cond(c(os) == "Windows", "uv.exe", "uv")
    local sep = cond(c(os) == "Windows", ";", ":")
    _bucket_setting uv `"`macval(config)'"'
    local uv `"`r(value)'"'
    local from `"`r(from)'"'
    if `"`macval(uv)'"' != "" {
        mata: st_local("uv", _bucket_home(st_local("uv"), st_local("home")))
        capture confirm file `"`macval(uv)'"'
        if _rc {
            if "`from'" == "config file" {
                mata: errprintf("uv in the config file %s is %s, which does not exist: set it to the path of uv, or delete the line\n", st_local("config"), st_local("uv"))
            }
            else mata: errprintf("BUCKET_UV is %s, which does not exist: set it to the path of uv, or clear it\n", st_local("uv"))
            exit 199
        }
    }
    _bucket_setting uv_dirs `"`macval(config)'"'
    local dirs `"`r(value)'"'
    local dirsfrom `"`r(from)'"'
    if `"`macval(dirs)'"' == "" {
        local dirs = cond(c(os) == "Windows", "~/.local/bin", "~/.local/bin:/opt/homebrew/bin:/usr/local/bin")
        local dirsfrom default
    }
    if `"`macval(uv)'"' == "" {
        local path : environment PATH
        foreach list in path dirs {
            local items : subinstr local `list' "`sep'" `"" ""', all
            local items `""`items'""'
            foreach dir of local items {
                mata: st_local("dir", _bucket_home(st_local("dir"), st_local("home")))
                capture confirm file `"`dir'/`exe'"'
                if `"`dir'"' != "" & !_rc {
                    local uv `"`dir'/`exe'"'
                    local from = cond("`list'" == "path", "PATH", "uv_dirs")
                    continue, break
                }
            }
            if `"`uv'"' != "" continue, break
        }
    }
    if `"`macval(uv)'"' == "" {
        di as err "bucket needs uv, which runs its Python part, and cannot find it: install uv (see https://docs.astral.sh/uv/), or set global BUCKET_UV to its path"
        exit 199
    }
    return local uv `"`macval(uv)'"'
    return local from `"`from'"'
    return local dirs `"`macval(dirs)'"'
    return local dirsfrom `"`dirsfrom'"'
end


* bucket's config file: global or environment variable BUCKET_CONFIG; else
* ~/.config/bucket/config.yaml (Windows: %APPDATA%\bucket\config.yaml). Returns r(path), and
* r(from), where that came from. bucket_script reads the file; the ado reads only uv and uv_dirs.
program _bucket_configfile, rclass
    args home
    mata: st_local("path", st_global("BUCKET_CONFIG"))
    local from global BUCKET_CONFIG
    if `"`macval(path)'"' == "" {
        local path : environment BUCKET_CONFIG
        local from environment variable BUCKET_CONFIG
    }
    if `"`macval(path)'"' == "" {
        local appdata : environment APPDATA
        if c(os) == "Windows" & `"`macval(appdata)'"' != "" local path `"`macval(appdata)'\bucket\config.yaml"'
        else local path "~/.config/bucket/config.yaml"
        local from default
    }
    mata: st_local("path", _bucket_home(st_local("path"), st_local("home")))
    return local path `"`macval(path)'"'
    return local from `"`from'"'
end


* A setting the ado needs before bucket_script runs: global BUCKET_<KEY>, else the environment
* variable of that name, else the key in the config file. Returns r(value), and r(from), where
* it came from ("" for none of them).
program _bucket_setting, rclass
    args key config
    local name = "BUCKET_" + strupper("`key'")
    mata: st_local("value", st_global("`name'"))
    local from global `name'
    if `"`macval(value)'"' == "" {
        local value : environment `name'
        local from environment variable `name'
    }
    if `"`macval(value)'"' == "" {
        mata: st_local("value", _bucket_config(st_local("config"), st_local("key")))
        local from config file
    }
    if `"`macval(value)'"' == "" local from
    return local value `"`macval(value)'"'
    return local from `"`from'"'
end


* Several files read as one, some of them .dta or CSV files (bucket_script's read_mixed says
* which, in the result do-file, include'd again here). Each part is loaded on its own: the
* Parquet files, already joined into one file with the column that says which file each row
* came from (s3generate: _source, or generate()'s name); each .dta or CSV file whole, with the
* varlist applied, and given that column. Each is saved in the run folder. Then each column
* that is numeric in some parts and a string in others becomes a string in all, with a note,
* as do the notes on columns that some parts lack, and the parts are appended.
program _bucket_parts
    syntax , result(string asis) [reader(string asis)]
    quietly include `result'
    local source `s3generate'
    local tokens `"`macval(s3vars)'"'
    local matched `"`macval(s3matched)'"'
    local seen
    forvalues i = 1/`s3nparts' {
        local path `"`macval(s3part`i'path)'"'
        if "`s3part`i'ext'" == ".parquet" {
            capture noisily `reader' `"`macval(path)'"', clear
            if _rc == 3598 exit 909             // how import parquet says memory ran out
            if _rc exit _rc
            if `s3part`i'empty' quietly drop in 1   // the missing row that stands in for no rows
        }
        else if "`s3part`i'ext'" == ".dta" & `"`macval(tokens)'"' == "" {
            use `"`macval(path)'"', clear
        }
        else if "`s3part`i'ext'" == ".dta" {
            quietly describe using `"`macval(path)'"', varlist
            local n = r(N)
            mata: _bucket_select(st_global("r(varlist)"))
            if "`select'" != "" use `select' using `"`macval(path)'"', clear
            else {
                clear
                if `n' quietly set obs `n'
            }
        }
        else {
            quietly import delimited using `"`macval(path)'"', clear
            if `"`macval(tokens)'"' != "" {
                mata: _bucket_select(invtokens(st_varname(1..st_nvar())))
                local n = _N
                if "`select'" != "" keep `select'
                else {
                    clear
                    if `n' quietly set obs `n'
                }
            }
        }
        * The key is S3's, so it is tested in Mata: in a Stata expression, a "' it held would
        * end the quotes and the rest would run
        mata: st_local("haskey", strofreal(st_local("s3part`i'key") != ""))
        if `haskey' {
            capture confirm new variable `source'
            if _rc {
                mata: errprintf("the files of %s have a column %s already, the name bucket gives the column that says which file each row came from: name another with generate()\n", st_local("s3label"), st_local("source"))
                exit 110
            }
            mata: _bucket_source(st_local("source"), st_local("s3part`i'key"))
        }
        mata: _bucket_record(`i')
        quietly save `"`macval(s3partsdir)'/`i'.dta"', replace
    }
    * Every name of the varlist selects a column in at least one file
    if `"`macval(tokens)'"' != "" {
        mata: _bucket_unmatched()
        if `"`macval(unmatched)'"' != "" {
            mata: errprintf("variable %s not found in %s%s\n", st_local("unmatched"), st_local("s3label"), st_local("close"))
            exit 111
        }
    }
    mata: _bucket_plan()
    forvalues j = 1/`nnotes' {
        mata: printf("{txt}%s\n", st_local("note`j'"))
    }
    forvalues i = 1/`s3nparts' {
        if "`conv`i''" != "" {
            quietly use `"`macval(s3partsdir)'/`i'.dta"', clear
            foreach v of local conv`i' {
                mata: _bucket_text("`v'")
            }
            quietly save `"`macval(s3partsdir)'/`i'.dta"', replace
        }
    }
    clear
    forvalues i = 1/`s3nparts' {
        quietly append using `"`macval(s3partsdir)'/`i'.dta"'
    }
    if `"`macval(tokens)'"' != "" {
        mata: _bucket_select(invtokens(st_varname(1..st_nvar())))
        order `select'
    }
    order `source', last
end


version 14
mata:

// A new run folder, <c(tmpdir)>/bucket-<a new Stata tempfile name>, made here so that no
// other run, in this session or another, can have it. It sits in the temp folder itself, not
// in a folder of bucket's there: in a temp folder users share (/tmp on Linux), such a folder
// would belong to whoever made it first, and could not hold another user's run folders, nor
// keep them safe. bucket_script makes it private (0700) before it puts anything in it.
string scalar _bucket_rundir()
{
    string scalar dir
    real scalar i

    for (i = 1; i <= 100; i++) {
        dir = pathjoin(c("tmpdir"), "bucket-" + pathbasename(st_tempfilename()))
        if (_mkdir(dir) == 0) return(dir)
    }
    errprintf("the bucket command cannot make a folder in %s\n", c("tmpdir"))
    exit(603)
}

// Make each file, empty; an error if one exists already (fopen's "w" makes a new file only)
void _bucket_claim(string rowvector paths)
{
    real scalar i, fh

    for (i = 1; i <= length(paths); i++) {
        fh = _fopen(paths[i], "w")
        if (fh < 0) {
            errprintf("the bucket command cannot make its temp file %s: a file of that name exists already, or the folder cannot be written\n", paths[i])
            exit(-fh)
        }
        fclose(fh)
    }
}

// Whether bucket_script wrote the result whole: it ends with this line
real scalar _bucket_written(string scalar path)
{
    string colvector lines

    lines = cat(path)
    return(rows(lines) > 0 ? lines[rows(lines)] == "* the end of bucket_script's result" : 0)
}

// The request for bucket_script: a name=value line for each of the caller's locals named,
// written as is, whatever characters the values hold, each line ending in \n alone (as fput
// would end it in \r\n on Windows)
void _bucket_request(string scalar path, string rowvector names)
{
    real scalar fh, i

    fh = fopen(path, "w")
    for (i = 1; i <= length(names); i++) fwrite(fh, names[i] + "=" + st_local(names[i]) + char(10))
    fclose(fh)
}

// A manifest's path, made absolute against the working folder (bucket_script makes ~ absolute)
string scalar _bucket_fullpath(string scalar path)
{
    if (pathisabs(path) | substr(path, 1, 1) == "~") return(path)
    return(pathjoin(pwd(), path))
}

// The file that says uv has set up Python and packages for this lock file: in the temp folder,
// beside the run folders, named by a hash of the lock file beside the script ("" if it cannot
// be read)
string scalar _bucket_marker(string scalar script)
{
    real scalar fh
    string scalar text, chunk

    fh = _fopen(script + ".lock", "r")
    if (fh < 0) return("")
    text = ""
    while ((chunk = fread(fh, 65536)) != J(0, 0, "")) text = text + chunk
    fclose(fh)
    return(pathjoin(c("tmpdir"), "bucket-uv-ready-" + strofreal(hash1(text), "%12.0f")))
}

void _bucket_touch(string scalar path)
{
    real scalar fh

    if (path == "") return
    fh = _fopen(path, "w")
    if (fh >= 0) fclose(fh)
}

// Whether a file holds anything
real scalar _bucket_filled(string scalar path)
{
    real scalar fh, filled

    fh = _fopen(path, "r")
    if (fh < 0) return(0)
    filled = fread(fh, 1) != J(0, 0, "")
    fclose(fh)
    return(filled)
}

// Delete a run folder and everything in it
void _bucket_rmtree(string scalar dir)
{
    string scalar parent, name

    if (dir == "" | !direxists(dir)) return
    pathsplit(dir, parent, name)
    if (substr(name, 1, 7) != "bucket-") return  // only ever a run folder
    _bucket_rmcontents(dir)
}

void _bucket_rmcontents(string scalar dir)
{
    string colvector items
    real scalar i

    items = dir(dir, "files", "*", 1)
    for (i = 1; i <= rows(items); i++) (void) _unlink(items[i])
    items = dir(dir, "dirs", "*", 1)
    for (i = 1; i <= rows(items); i++) _bucket_rmcontents(items[i])
    (void) _rmdir(dir)
}


// path, with a ~ at its start for the home folder, as Python's os.path.expanduser
string scalar _bucket_home(string scalar path, string scalar home)
{
    if (path == "~") return(home)
    if (substr(path, 1, 2) == "~/" | substr(path, 1, 2) == "~" + char(92)) return(home + substr(path, 2, .))
    return(path)
}

// The value the config file at path gives key ("" if none, or no file), read as bucket_script
// reads it (read_config): the line "key: value", the value as it is between quotes, or else
// up to a # after a space
string scalar _bucket_config(string scalar path, string scalar key)
{
    string colvector lines
    string scalar line, value, q
    real scalar i, close

    if (path == "" | !fileexists(path)) return("")
    lines = cat(path)
    for (i = 1; i <= rows(lines); i++) {
        line = lines[i]
        if (i == 1 & substr(line, 1, 3) == char(239) + char(187) + char(191)) line = substr(line, 4, .)
        if (substr(line, -1, 1) == char(13)) line = substr(line, 1, strlen(line) - 1)
        if (!ustrregexm(line, "^" + key + "[ \t]*:(?:[ \t](.*))?$")) continue
        value = ustrtrim(ustrregexs(1))
        q = substr(value, 1, 1)
        if (q == char(34) | q == char(39)) {
            close = strpos(substr(value, 2, .), q)
            return(close ? substr(value, 2, close - 1) : "")
        }
        if (q == "#") return("")
        return(ustrtrim(ustrregexra(value, "[ \t]#.*$", "")))
    }
    return("")
}

// The columns a varlist (local tokens) selects from namelist, a part's columns in its order,
// as local select: in the varlist's order, each once. As in Stata, * stands for any characters
// and ? for one, and a-b is every column from a to b; a name that selects none here leaves the
// part without it, missing for its rows. The names that select any are added to local matched,
// and the part's columns to local seen.
void _bucket_select(string scalar namelist)
{
    string rowvector names, toks, picked
    string scalar token, matched
    real rowvector hit
    real scalar i, j, dash, a, b

    names = tokens(namelist)
    toks = tokens(st_local("tokens"))
    picked = J(1, 0, "")
    matched = st_local("matched")
    for (i = 1; i <= cols(toks); i++) {
        token = toks[i]
        hit = J(1, 0, .)
        for (j = 1; j <= cols(names); j++) {
            if (names[j] == token | ((strpos(token, "*") | strpos(token, "?")) & strmatch(names[j], token))) hit = hit, j
        }
        dash = strpos(token, "-")
        if (!cols(hit) & dash) {
            a = _bucket_index(names, substr(token, 1, dash - 1))
            b = _bucket_index(names, substr(token, dash + 1, .))
            if (a & b & a <= b) hit = a..b
        }
        for (j = 1; j <= cols(hit); j++) {
            if (!anyof(picked, names[hit[j]])) picked = picked, names[hit[j]]
        }
        if (cols(hit)) matched = matched + " " + token
    }
    st_local("select", invtokens(picked))
    st_local("matched", matched)
    st_local("seen", st_local("seen") + " " + namelist)
}

real scalar _bucket_index(string rowvector names, string scalar name)
{
    real scalar j

    for (j = 1; j <= cols(names); j++) if (names[j] == name) return(j)
    return(0)
}

// The first name of the varlist (local tokens) that selects a column in no part (it is not in
// local matched), as local unmatched; and in local close, the columns of the parts (locals seen
// and p<i>names) whose names differ from it only in case
void _bucket_unmatched()
{
    string rowvector toks, matched, names, close
    real scalar i, j, k

    toks = tokens(st_local("tokens"))
    matched = tokens(st_local("matched"))
    st_local("unmatched", "")
    for (i = 1; i <= cols(toks); i++) {
        if (anyof(matched, toks[i])) continue
        close = J(1, 0, "")
        for (k = 0; k <= strtoreal(st_local("s3nparts")); k++) {
            names = tokens(k ? st_local("p" + strofreal(k) + "names") : st_local("seen"))
            for (j = 1; j <= cols(names); j++) {
                if (strlower(names[j]) == strlower(toks[i]) & !anyof(close, names[j])) close = close, names[j]
            }
        }
        st_local("unmatched", toks[i])
        st_local("close", cols(close) ? "; close names: " + invtokens(close[1..min((3, cols(close)))], ", ") : "")
        return
    }
}

// A variable name (_source, or generate()'s name) holding key, the S3 key of the part's file,
// in every row
void _bucket_source(string scalar name, string scalar key)
{
    real scalar n

    n = max((1, strlen(key)))
    (void) st_addvar(n > 2045 ? "strL" : "str" + strofreal(n), name)
    if (st_nobs()) st_sstore(., name, J(st_nobs(), 1, key))
}

// Part i's columns, and whether each is a string, as locals p<i>names and p<i>str
void _bucket_record(real scalar i)
{
    string scalar isstr
    real scalar k

    isstr = ""
    for (k = 1; k <= st_nvar(); k++) isstr = isstr + (st_isstrvar(k) ? " 1" : " 0")
    st_local("p" + strofreal(i) + "names", st_nvar() ? invtokens(st_varname(1..st_nvar())) : "")
    st_local("p" + strofreal(i) + "str", isstr)
}

// From the parts' columns (locals p<i>names and p<i>str), the notes on them, as bucket_script
// words them for Parquet files: a line for each column that is numeric in some parts and a
// string in others, which is read as a string (local conv<i>: the columns part i converts), and
// one for each column that some parts lack. Locals nnotes, note1, note2, ...
void _bucket_plan()
{
    transmorphic index
    string rowvector all, names
    real rowvector isstr
    real matrix kind
    real colvector files, num, str, miss
    string scalar text, source
    real scalar n, i, j, k, nnotes, nn, ns

    n = strtoreal(st_local("s3nparts"))
    source = st_local("source")
    index = asarray_create()
    all = J(1, 0, "")
    files = J(n, 1, .)
    for (i = 1; i <= n; i++) {
        files[i] = strtoreal(st_local("s3part" + strofreal(i) + "n"))
        names = tokens(st_local("p" + strofreal(i) + "names"))
        for (j = 1; j <= cols(names); j++) {
            if (names[j] != source & !asarray_contains(index, names[j])) {
                all = all, names[j]
                asarray(index, names[j], cols(all))
            }
        }
    }
    kind = J(n, cols(all), 0)  // 0: not in the part, 1: numeric, 2: a string
    for (i = 1; i <= n; i++) {
        names = tokens(st_local("p" + strofreal(i) + "names"))
        isstr = strtoreal(tokens(st_local("p" + strofreal(i) + "str")))
        for (j = 1; j <= cols(names); j++) {
            if (names[j] != source) kind[i, asarray(index, names[j])] = 1 + isstr[j]
        }
        st_local("conv" + strofreal(i), "")
    }
    nnotes = 0
    for (k = 1; k <= cols(all); k++) {
        num = vec(selectindex(kind[., k] :== 1))  // vec(): selectindex() of a 1 x 1 may give a 1 x 0
        str = vec(selectindex(kind[., k] :== 2))
        miss = vec(selectindex(kind[., k] :== 0))
        if (length(num) & length(str)) {
            nn = sum(files[num])
            ns = sum(files[str])
            if (nn > ns | (nn == ns & num[1] < str[1])) {
                text = "is numeric in " + _bucket_count(nn) + " and string in " + _bucket_count(ns) + " (" + _bucket_some(str) + ")"
            }
            else text = "is string in " + _bucket_count(ns) + " and numeric in " + _bucket_count(nn) + " (" + _bucket_some(num) + ")"
            st_local("note" + strofreal(++nnotes), "column " + all[k] + " " + text + ": read as a string, the numbers as text")
            for (i = 1; i <= length(num); i++) {
                st_local("conv" + strofreal(num[i]), st_local("conv" + strofreal(num[i])) + " " + all[k])
            }
        }
        if (length(miss)) {
            text = "is not in " + _bucket_count(sum(files[miss])) + " (" + _bucket_some(miss) + "): missing for their rows"
            st_local("note" + strofreal(++nnotes), "column " + all[k] + " " + text)
        }
    }
    st_local("nnotes", strofreal(nnotes))
}

string scalar _bucket_count(real scalar n)
{
    return(strofreal(n) + (n == 1 ? " file" : " files"))
}

// The files of the parts named, as a note shows them: the first three (locals s3part<i>l1 to
// l3), and how many more
string scalar _bucket_some(real colvector parts)
{
    string rowvector shown
    string scalar label
    real scalar i, j, total

    shown = J(1, 0, "")
    total = 0
    for (i = 1; i <= length(parts); i++) {
        total = total + strtoreal(st_local("s3part" + strofreal(parts[i]) + "n"))
        for (j = 1; j <= 3; j++) {
            label = st_local("s3part" + strofreal(parts[i]) + "l" + strofreal(j))
            if (label != "" & cols(shown) < 3) shown = shown, label
        }
    }
    return(invtokens(shown, ", ") + (total > cols(shown) ? " and " + strofreal(total - cols(shown)) + " more" : ""))
}

// Numeric variable v becomes a string variable of the same name, place and variable label: each
// number as the shortest text that reads back as the same number (as a float, for a float
// variable); . as "", and .a to .z as they are. A value label it had is no longer attached.
void _bucket_text(string scalar v)
{
    real colvector x, todo, back, done, miss
    string colvector s, t
    string scalar label, tmp
    real scalar isfloat, width, n

    x = st_data(., v)
    isfloat = st_vartype(v) == "float"
    s = J(rows(x), 1, "")
    // vec(): selectindex() and select() of a 1 x 1 may give a 1 x 0
    todo = vec(selectindex(x :< .))
    for (width = 9; width <= 24 & length(todo); width++) {
        t = strtrim(strofreal(x[todo], "%" + strofreal(width) + ".0g"))
        back = strtoreal(t)
        if (isfloat) back = floatround(back)
        done = vec(selectindex(back :== x[todo]))
        if (length(done)) s[todo[done]] = t[done]
        todo = vec(select(todo, back :!= x[todo]))
    }
    if (length(todo)) s[todo] = strtrim(strofreal(x[todo], "%24.0g"))
    miss = vec(selectindex(x :> .))
    if (length(miss)) s[miss] = strofreal(x[miss])
    n = rows(s) ? max((1, max(strlen(s)))) : 1
    label = st_varlabel(v)
    tmp = st_tempname()
    (void) st_addvar(n > 2045 ? "strL" : "str" + strofreal(n), tmp)
    st_sstore(., tmp, s)
    stata("order " + tmp + ", after(" + v + ")")
    st_dropvar(v)
    st_varrename(tmp, v)
    st_varlabel(v, label)
}

end
