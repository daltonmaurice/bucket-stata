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
    * uv. User-supplied and S3-supplied strings are never interpolated into Stata expressions
    * (where an embedded "' would end compound quotes) and are never expanded as macros: every
    * check and string construction runs in Mata via st_local().
    mata: _bucket_flag("usingform", _bucket_nonempty("using"))
    mata: _bucket_flag("hasmanifest", _bucket_nonempty("manifest"))
    local describe 0
    local cacheclear 0
    local settings 0
    local settingsuv 0
    local url
    local vars
    if `hasmanifest' {
        if `usingform' {
            di as err "give either manifest() or a path after using, not both"
            exit 198
        }
        mata: st_local("vars", st_local("target"))
        mata: st_local("manifest", _bucket_fullpath(st_local("manifest")))
    }
    else if `usingform' {
        mata: st_local("url", st_local("using"))
        mata: st_local("vars", st_local("target"))
        mata: _bucket_flag("describe", _bucket_eq("vars", "describe"))
        if `describe' local vars
    }
    else {
        mata: _bucket_flag("cacheclear", _bucket_eq("target", "cache clear"))
        mata: _bucket_flag("settings", _bucket_eq("target", "settings"))
        mata: _bucket_flag("settingsuv", _bucket_eq("target", "settings uv"))
        if !`cacheclear' & !`settings' & !`settingsuv' {
            gettoken url rest : target
            mata: _bucket_flag("badtarget", !_bucket_nonempty("url") | _bucket_nonempty("rest"))
            if `badtarget' {
                di as err "give one s3://BUCKET/KEY path, in quotes if it contains spaces"
                exit 198
            }
        }
    }
    * As use does, before anything else: changed data in memory need clear, even offline
    mata: _bucket_flag("hasclear", _bucket_nonempty("clear"))
    if !`describe' & !`cacheclear' & !`settings' & !`settingsuv' & !`hasclear' & c(changed) error 4

    * The options, as the links for a folder's files repeat them (not md5(), which is one file's)
    mata: st_local("opts", _bucket_build_opts())
    mata: _bucket_flag("cache", _bucket_nonempty("cache"))
    mata: _bucket_flag("allfiles", _bucket_nonempty("allfiles"))

    * The settings: bucket_script takes each from an option, a Stata global BUCKET_<KEY> (passed on
    * here as g_<key>), an environment variable, the config file or its default. The ado finds the
    * config file, and uv (with uv_dirs), itself in Mata, as it needs uv to run bucket_script.
    foreach key in endpoint profile region mintd_profile mintd_config mintd_endpoint_key cache ///
        aws_config_file aws_credentials_file {
        mata: st_local("g_`key'", st_global("BUCKET_" + strupper("`key'")))
    }
    local home : environment `=cond(c(os) == "Windows", "USERPROFILE", "HOME")'
    local env_config : environment BUCKET_CONFIG
    local env_appdata : environment APPDATA
    local env_uv : environment BUCKET_UV
    local env_uv_dirs : environment BUCKET_UV_DIRS
    local env_path : environment PATH
    mata: _bucket_resolve_config()

    * Whether a Parquet reader is installed
    local reader
    capture which import_parquet
    if !_rc local reader import parquet using
    else {
        capture which pq
        if !_rc local reader pq use using
    }
    mata: _bucket_flag("parquet_ok", _bucket_nonempty("reader"))

    mata: _bucket_find_uv()
    if `settingsuv' {
        * The uv bucket runs its Python part with, and where it came from, with no Python run:
        * for other commands that run a Python part with uv, such as mintd use
        mata: printf("{txt}uv: %s (%s)\n", _bucket_smcl(st_local("uv")), _bucket_smcl(st_local("uvfrom")))
        return local uv `"`macval(uv)'"'
        return local from `"`macval(uvfrom)'"'
        return local config `"`macval(config)'"'
        exit
    }
    mata: st_local("script", _bucket_find_script(st_local("home")))
    mata: _bucket_flag("hasscript", _bucket_nonempty("script"))
    if !`hasscript' {
        di as err "bucket_script is missing from the ado-path: reinstall the bucket command with {bf:net install bucket, replace}"
        exit 601
    }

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
    mata: st_local("marker", _bucket_marker(st_local("script"), st_local("home")))
    mata: st_local("firstrun", strofreal(!fileexists(st_local("marker"))))
    if `firstrun' {
        di as txt "(the bucket command runs its Python part with uv; a first run on this computer installs Python and packages, which can take a minute)"
    }
    mata: st_local("cmd", _bucket_shell_cmd(st_local("uv"), st_local("script"), st_local("request"), st_local("result"), st_local("stderr"), st_local("rundir")))
    quietly shell `macval(cmd)'

    * Run only a result bucket_script wrote whole: it ends with its last line
    mata: st_local("written", strofreal(_bucket_written(st_local("result"))))
    if !`written' {
        mata: _bucket_rmtree(st_local("rundir"))
        mata: st_local("said", strofreal(_bucket_filled(st_local("stderr"))))
        if `said' {
            capture noisily type `"`macval(stderr)'"'
            di as err "uv could not run the bucket command's Python part (uv's messages are above); a first run needs the internet to install Python and packages"
        }
        else {
            mata: errprintf("%s ran but printed nothing, and did not run the bucket command's Python part: check that it is uv, or set global BUCKET_UV to the path of uv\n", _bucket_smcl(st_local("uv")))
        }
        exit 199
    }
    if `firstrun' mata: _bucket_touch(st_local("marker"))
    quietly include `"`macval(result)'"'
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
        mata: _bucket_flag("hassummary", _bucket_nonempty("s3summary"))
        if `hassummary' mata: printf("{txt}%s\n", st_local("s3summary"))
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
    mata: _bucket_flag("hasloading", _bucket_nonempty("s3loading"))
    if `hasloading' mata: printf("{txt}%s\n", st_local("s3loading"))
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
            capture noisily frame `assembly': _bucket_parts, result(`"`macval(result)'"') reader(`reader')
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
            capture noisily _bucket_parts, result(`"`macval(result)'"') reader(`reader')
            local rc = _rc
            if `rc' & `preserved' restore
            else if `rc' clear
            else if `preserved' restore, not
        }
    }
    else {
        mata: _bucket_flag("isdta", _bucket_eq("s3ext", ".dta"))
        mata: _bucket_flag("iscsv", _bucket_eq("s3ext", ".csv"))
        mata: _bucket_flag("isparquet", _bucket_eq("s3ext", ".parquet"))
        mata: _bucket_flag("hasvars", _bucket_nonempty("vars"))
        if `isdta' & `hasvars' {
            * Resolve vars against the .dta file's columns in Mata so macro references or
            * use clauses (if, in, using) in vars can never be expanded or executed
            capture describe using `"`macval(s3dest)'"', varlist
            local rc = _rc
            if `rc' {
                capture noisily describe using `"`macval(s3dest)'"', varlist
                local rc = _rc
            }
            else {
                mata: _bucket_select_one(st_global("r(varlist)"), st_local("vars"))
                mata: _bucket_flag("hasunmatched", _bucket_nonempty("unmatched"))
                if `hasunmatched' {
                    mata: errprintf("variable %s not found in %s%s\n", _bucket_smcl(st_local("unmatched")), _bucket_smcl(st_local("s3url")), _bucket_smcl(st_local("close")))
                    local rc 111
                }
                else {
                    mata: _bucket_flag("hasselect", _bucket_nonempty("select"))
                    if `hasselect' capture noisily use `select' using `"`macval(s3dest)'"', clear
                    else capture noisily use `"`macval(s3dest)'"', clear
                    local rc = _rc
                }
            }
        }
        else {
            if `isdta' local load use
            else if `iscsv' local load import delimited using
            else local load `reader'
            capture noisily `load' `"`macval(s3dest)'"', clear
            local rc = _rc
            if `rc' == 3598 & `isparquet' local rc 909    // how import parquet says memory ran out
            if !`rc' & `s3emptyrow' quietly drop in 1    // the missing row that stands in for no rows
        }
    }
    mata: _bucket_rmtree(st_local("rundir"))
    if `rc' == 909 {
        mata: _bucket_flag("hasrows", _bucket_nonempty("s3rows"))
        if `hasrows' local what = strtrim(string(`s3rows', "%20.0fc")) + " rows (about `s3memory')"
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


* Several files read as one, some of them .dta or CSV files (bucket_script's read_mixed says
* which, in the result do-file, include'd again here). Each part is loaded on its own: the
* Parquet files, already joined into one file with the column that says which file each row
* came from (s3generate: _source, or generate()'s name); each .dta or CSV file whole, with the
* varlist applied, and given that column. Each is saved in the run folder. Then each column
* that is numeric in some parts and a string in others becomes a string in all, with a note,
* as do the notes on columns that some parts lack, and the parts are appended.
program _bucket_parts
    syntax , result(string) [reader(string)]
    quietly include `"`macval(result)'"'
    local source `s3generate'
    mata: st_local("tokens", st_local("s3vars"))
    mata: st_local("matched", st_local("s3matched"))
    mata: _bucket_flag("hastokens", _bucket_nonempty("tokens"))
    local seen
    forvalues i = 1/`s3nparts' {
        mata: st_local("path", st_local("s3part`i'path"))
        mata: _bucket_flag("isparquet", _bucket_eq("s3part`i'ext", ".parquet"))
        mata: _bucket_flag("isdta", _bucket_eq("s3part`i'ext", ".dta"))
        if `isparquet' {
            capture noisily `reader' `"`macval(path)'"', clear
            if _rc == 3598 exit 909             // how import parquet says memory ran out
            if _rc exit _rc
            if `s3part`i'empty' quietly drop in 1   // the missing row that stands in for no rows
        }
        else if `isdta' & !`hastokens' {
            use `"`macval(path)'"', clear
        }
        else if `isdta' {
            quietly describe using `"`macval(path)'"', varlist
            local n = r(N)
            mata: _bucket_select(st_global("r(varlist)"))
            mata: _bucket_flag("hasselect", _bucket_nonempty("select"))
            if `hasselect' use `select' using `"`macval(path)'"', clear
            else {
                clear
                if `n' quietly set obs `n'
            }
        }
        else {
            quietly import delimited using `"`macval(path)'"', clear
            if `hastokens' {
                mata: _bucket_select(invtokens(st_varname(1..st_nvar())))
                local n = _N
                mata: _bucket_flag("hasselect", _bucket_nonempty("select"))
                if `hasselect' keep `select'
                else {
                    clear
                    if `n' quietly set obs `n'
                }
            }
        }
        * The key is S3's, so it is tested in Mata: in a Stata expression, a "' it held would
        * end the quotes and the rest would run
        mata: _bucket_flag("haskey", _bucket_nonempty("s3part`i'key"))
        if `haskey' {
            capture confirm new variable `source'
            if _rc {
                mata: errprintf("the files of %s have a column %s already, the name bucket gives the column that says which file each row came from: name another with generate()\n", st_local("s3label"), _bucket_smcl(st_local("source")))
                exit 110
            }
            mata: _bucket_source(st_local("source"), st_local("s3part`i'key"))
        }
        mata: _bucket_record(`i')
        quietly save `"`macval(s3partsdir)'/`i'.dta"', replace
    }
    * Every name of the varlist selects a column in at least one file
    if `hastokens' {
        mata: _bucket_unmatched()
        mata: _bucket_flag("hasunmatched", _bucket_nonempty("unmatched"))
        if `hasunmatched' {
            mata: errprintf("variable %s not found in %s%s\n", _bucket_smcl(st_local("unmatched")), st_local("s3label"), _bucket_smcl(st_local("close")))
            exit 111
        }
    }
    mata: _bucket_plan()
    forvalues j = 1/`nnotes' {
        mata: printf("{txt}%s\n", st_local("note`j'"))
    }
    forvalues i = 1/`s3nparts' {
        mata: _bucket_flag("hasconv", _bucket_nonempty("conv`i'"))
        if `hasconv' {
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
    if `hastokens' {
        mata: _bucket_select(invtokens(st_varname(1..st_nvar())))
        order `select'
    }
    order `source', last
end


version 14
mata:

// Safe local predicates and option builder: never interpolate untrusted locals into Stata
// expressions, where an embedded "' would close compound quotes
real scalar _bucket_nonempty(string scalar name)
{
    return(st_local(name) != "")
}

real scalar _bucket_eq(string scalar name, string scalar val)
{
    return(st_local(name) == val)
}

void _bucket_flag(string scalar out, real scalar cond)
{
    st_local(out, cond ? "1" : "0")
}

// Escape SMCL braces in a single pass so user/path strings print as literal text
string scalar _bucket_smcl(string scalar s)
{
    string scalar out, ch
    real scalar n, i, start

    out = ""
    n = strlen(s)
    start = 1
    for (i = 1; i <= n; i++) {
        ch = substr(s, i, 1)
        if (ch == "{" | ch == "}") {
            if (i > start) out = out + substr(s, start, i - start)
            out = out + (ch == "{" ? "{c -(}" : "{c )-}")
            start = i + 1
        }
    }
    if (start <= n) out = out + substr(s, start, n - start + 1)
    return(out)
}

// Split s on exact separator sep, preserving spaces inside entries
string rowvector _bucket_split(string scalar s, string scalar sep)
{
    string rowvector out
    real scalar pos, seplen

    out = J(1, 0, "")
    if (s == "") return(out)
    seplen = strlen(sep)
    while ((pos = strpos(s, sep)) > 0) {
        out = out, substr(s, 1, pos - 1)
        s = substr(s, pos + seplen, .)
    }
    out = out, s
    return(out)
}

// Build the rerun-options string from the caller's option locals (excluding md5())
string scalar _bucket_build_opts()
{
    string rowvector valopts, flagopts
    string scalar opts, name, val
    real scalar i

    opts = ""
    valopts = ("where", "endpoint", "profile", "region", "generate")
    for (i = 1; i <= cols(valopts); i++) {
        name = valopts[i]
        val = st_local(name)
        if (val != "") opts = opts + " " + name + "(" + val + ")"
    }
    flagopts = ("allfiles", "cache", "clear")
    for (i = 1; i <= cols(flagopts); i++) {
        name = flagopts[i]
        if (st_local(name) != "") opts = opts + " " + name
    }
    return(strtrim(opts))
}

// Resolve bucket's config file: global BUCKET_CONFIG, else environment BUCKET_CONFIG, else
// ~/.config/bucket/config.yaml (Windows: %APPDATA%\bucket\config.yaml). Sets caller locals
// config and configfrom.
void _bucket_resolve_config()
{
    string scalar path, from, home, appdata

    home = st_local("home")
    path = st_global("BUCKET_CONFIG")
    from = "global BUCKET_CONFIG"
    if (path == "") {
        path = st_local("env_config")
        from = "environment variable BUCKET_CONFIG"
    }
    if (path == "") {
        appdata = st_local("env_appdata")
        if (c("os") == "Windows" & appdata != "") path = appdata + char(92) + "bucket" + char(92) + "config.yaml"
        else path = "~/.config/bucket/config.yaml"
        from = "default"
    }
    path = _bucket_home(path, home)
    st_local("config", path)
    st_local("configfrom", from)
}

// Resolve uv and uv_dirs in Mata: global/env BUCKET_UV, else config uv; else PATH, else
// uv_dirs (global/env BUCKET_UV_DIRS, else config uv_dirs, else defaults). Skips empty and
// current-directory entries in PATH and uv_dirs. Sets caller locals uv, uvfrom, uvdirs,
// uvdirsfrom.
void _bucket_find_uv()
{
    string scalar config, home, exe, sep, uv, from, dirs, dirsfrom, list, d, cand
    string rowvector items
    real scalar w, i

    config = st_local("config")
    home = st_local("home")
    exe = (c("os") == "Windows" ? "uv.exe" : "uv")
    sep = (c("os") == "Windows" ? ";" : ":")

    uv = st_global("BUCKET_UV")
    from = "global BUCKET_UV"
    if (uv == "") {
        uv = st_local("env_uv")
        from = "environment variable BUCKET_UV"
    }
    if (uv == "") {
        uv = _bucket_config(config, "uv")
        from = (uv != "" ? "config file" : "")
    }
    if (uv != "") {
        uv = _bucket_home(uv, home)
        if (!fileexists(uv) | direxists(uv)) {
            if (from == "config file") {
                errprintf("uv in the config file %s is %s, which does not exist: set it to the path of uv, or delete the line\n", _bucket_smcl(config), _bucket_smcl(uv))
            }
            else {
                errprintf("BUCKET_UV is %s, which does not exist: set it to the path of uv, or clear it\n", _bucket_smcl(uv))
            }
            exit(199)
        }
    }

    dirs = st_global("BUCKET_UV_DIRS")
    dirsfrom = "global BUCKET_UV_DIRS"
    if (dirs == "") {
        dirs = st_local("env_uv_dirs")
        dirsfrom = "environment variable BUCKET_UV_DIRS"
    }
    if (dirs == "") {
        dirs = _bucket_config(config, "uv_dirs")
        dirsfrom = (dirs != "" ? "config file" : "")
    }
    if (dirs == "") {
        dirs = (c("os") == "Windows" ? "~/.local/bin" : "~/.local/bin:/opt/homebrew/bin:/usr/local/bin")
        dirsfrom = "default"
    }

    if (uv == "") {
        for (w = 1; w <= 2 & uv == ""; w++) {
            list = (w == 1 ? st_local("env_path") : dirs)
            items = _bucket_split(list, sep)
            for (i = 1; i <= cols(items); i++) {
                d = items[i]
                if (d == "" | d == "." | d == "./" | d == "." + char(92)) continue
                d = _bucket_home(d, home)
                cand = pathjoin(d, exe)
                if (fileexists(cand) & !direxists(cand)) {
                    uv = cand
                    from = (w == 1 ? "PATH" : "uv_dirs")
                    break
                }
            }
        }
    }

    if (uv == "") {
        errprintf("bucket needs uv, which runs its Python part, and cannot find it: install uv (see https://docs.astral.sh/uv/), or set global BUCKET_UV to its path\n")
        exit(199)
    }
    st_local("uv", uv)
    st_local("uvfrom", from)
    st_local("uvdirs", dirs)
    st_local("uvdirsfrom", dirsfrom)
}

// Find bucket_script along c(adopath), skipping the current directory (".", "./", ".\")
// unless global BUCKET_DEV is non-empty so an untrusted working directory cannot hijack it
string scalar _bucket_find_script(string scalar home)
{
    string rowvector entries
    string scalar entry, dir, cand
    real scalar i, allow_cwd

    allow_cwd = st_global("BUCKET_DEV") != ""
    entries = _bucket_split(c("adopath"), ";")
    for (i = 1; i <= cols(entries); i++) {
        entry = strtrim(entries[i])
        if (entry == "") continue
        if (entry == "." | entry == "./" | entry == "." + char(92)) {
            if (!allow_cwd) continue
            dir = pwd()
        }
        else if (entry == "BASE") dir = c("sysdir_base")
        else if (entry == "SITE") dir = c("sysdir_site")
        else if (entry == "PERSONAL") dir = c("sysdir_personal")
        else if (entry == "PLUS") dir = c("sysdir_plus")
        else if (entry == "OLDPLACE") dir = c("sysdir_oldplace")
        else if (entry == "STATA") dir = c("sysdir_stata")
        else dir = entry
        if (dir == "") continue
        dir = _bucket_home(dir, home)
        cand = pathjoin(dir, "bucket_script")
        if (fileexists(cand) & !direxists(cand)) return(cand)
        cand = pathjoin(pathjoin(dir, "b"), "bucket_script")
        if (fileexists(cand) & !direxists(cand)) return(cand)
    }
    return("")
}

// POSIX single-quote escaping for /bin/sh: wrap in '...' and escape ' as '\''
string scalar _bucket_sh_quote(string scalar s)
{
    return("'" + subinstr(s, "'", "'" + char(92) + "''", .) + "'")
}

// Windows cmd.exe double-quote validation and wrapping: reject characters that can break out
// of quotes or expand environment variables in cmd.exe (", %, control chars, trailing \)
string scalar _bucket_win_quote(string scalar s, string scalar rundir)
{
    real scalar n, i, b

    n = strlen(s)
    for (i = 1; i <= n; i++) {
        b = ascii(substr(s, i, 1))
        if (b < 32 | b == 127 | b == 34 | b == 37) {
            _bucket_rmtree(rundir)
            errprintf("bucket cannot pass a path with quotes, percent signs or control characters to the Windows shell: %s\n", _bucket_smcl(s))
            exit(198)
        }
    }
    if (n > 0 & substr(s, n, 1) == char(92)) {
        _bucket_rmtree(rundir)
        errprintf("bucket cannot pass a path ending in a backslash to the Windows shell: %s\n", _bucket_smcl(s))
        exit(198)
    }
    return(char(34) + s + char(34))
}

// Construct the shell command string cleanly in Mata; caller runs `quietly shell `macval(cmd)''
string scalar _bucket_shell_cmd(string scalar uv, string scalar script, string scalar request,
    string scalar result, string scalar stderr, string scalar rundir)
{
    if (c("os") == "Windows") {
        return(char(34) + _bucket_win_quote(uv, rundir) + " run --locked --script " +
            _bucket_win_quote(script, rundir) + " " + _bucket_win_quote(request, rundir) + " " +
            _bucket_win_quote(result, rundir) + " > " + _bucket_win_quote(stderr, rundir) + " 2>&1" + char(34))
    }
    return(_bucket_sh_quote(uv) + " run --locked --script " + _bucket_sh_quote(script) + " " +
        _bucket_sh_quote(request) + " " + _bucket_sh_quote(result) + " > " + _bucket_sh_quote(stderr) + " 2>&1")
}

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
    errprintf("the bucket command cannot make a folder in %s\n", _bucket_smcl(c("tmpdir")))
    exit(603)
}

// Make each file, empty; an error if one exists already (fopen's "w" makes a new file only)
void _bucket_claim(string rowvector paths)
{
    real scalar i, fh

    for (i = 1; i <= length(paths); i++) {
        fh = _fopen(paths[i], "w")
        if (fh < 0) {
            errprintf("the bucket command cannot make its temp file %s: a file of that name exists already, or the folder cannot be written\n", _bucket_smcl(paths[i]))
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

// JSON-escape a UTF-8 string scalar (quotes, backslashes, and control characters 0x00-0x1f, 0x7f)
string scalar _bucket_json_str(string scalar s)
{
    string scalar out, hex, esc
    real scalar n, i, start, b

    hex = "0123456789abcdef"
    out = char(34)
    n = strlen(s)
    start = 1
    for (i = 1; i <= n; i++) {
        b = ascii(substr(s, i, 1))
        if (b == 34 | b == 92 | b < 32 | b == 127) {
            if (i > start) out = out + substr(s, start, i - start)
            if (b == 34) esc = char(92) + char(34)
            else if (b == 92) esc = char(92) + char(92)
            else if (b == 8) esc = char(92) + "b"
            else if (b == 9) esc = char(92) + "t"
            else if (b == 10) esc = char(92) + "n"
            else if (b == 12) esc = char(92) + "f"
            else if (b == 13) esc = char(92) + "r"
            else esc = char(92) + "u00" + substr(hex, floor(b / 16) + 1, 1) + substr(hex, mod(b, 16) + 1, 1)
            out = out + esc
            start = i + 1
        }
    }
    if (start <= n) out = out + substr(s, start, n - start + 1)
    return(out + char(34))
}

// The request for bucket_script: a single valid UTF-8 JSON object mapping each named caller
// local to its exact string value, so embedded newlines or quotes can never smuggle keys
void _bucket_request(string scalar path, string rowvector names)
{
    real scalar fh, i

    fh = fopen(path, "w")
    fwrite(fh, "{")
    for (i = 1; i <= length(names); i++) {
        if (i > 1) fwrite(fh, ",")
        fwrite(fh, _bucket_json_str(names[i]) + ":" + _bucket_json_str(st_local(names[i])))
    }
    fwrite(fh, "}" + char(10))
    fclose(fh)
}

// A manifest's path, made absolute against the working folder (bucket_script makes ~ absolute)
string scalar _bucket_fullpath(string scalar path)
{
    if (pathisabs(path) | substr(path, 1, 1) == "~") return(path)
    return(pathjoin(pwd(), path))
}

// The file that says uv has set up Python and packages for this lock file: in the temp folder,
// named by a per-user hash of the lock file beside the script ("" if it cannot be read) so
// users sharing /tmp do not collide
string scalar _bucket_marker(string scalar script, string scalar home)
{
    real scalar fh
    string scalar text, chunk

    fh = _fopen(script + ".lock", "r")
    if (fh < 0) return("")
    text = ""
    while ((chunk = fread(fh, 65536)) != J(0, 0, "")) text = text + chunk
    fclose(fh)
    return(pathjoin(c("tmpdir"), "bucket-uv-ready-" + strofreal(hash1(text + char(10) + c("username") + char(10) + home), "%12.0f")))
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

// Delete a run folder and everything in it, refusing to follow symlinks outside it
void _bucket_rmtree(string scalar dir)
{
    string scalar parent, name, tmp, orig, real_tmp, real_dir, sep

    if (dir == "" | !direxists(dir)) return
    pathsplit(dir, parent, name)
    if (substr(name, 1, 7) != "bucket-") return  // only ever a run folder
    tmp = c("tmpdir")
    if (strlen(tmp) > 1 & (substr(tmp, -1, 1) == "/" | substr(tmp, -1, 1) == char(92))) tmp = substr(tmp, 1, strlen(tmp) - 1)
    if (strlen(parent) > 1 & (substr(parent, -1, 1) == "/" | substr(parent, -1, 1) == char(92))) parent = substr(parent, 1, strlen(parent) - 1)
    if (parent != tmp) return  // only ever inside Stata's temp folder
    sep = (c("os") == "Windows" ? char(92) : "/")
    orig = pwd()
    if (_chdir(c("tmpdir")) != 0) return
    real_tmp = pwd()
    if (substr(real_tmp, -1, 1) != "/" & substr(real_tmp, -1, 1) != char(92)) real_tmp = real_tmp + sep
    if (_chdir(dir) != 0) {
        (void) _chdir(orig)
        return
    }
    real_dir = pwd()
    (void) _chdir(orig)
    if (substr(real_dir, -1, 1) != "/" & substr(real_dir, -1, 1) != char(92)) real_dir = real_dir + sep
    if (strlen(real_dir) <= strlen(real_tmp) | substr(real_dir, 1, strlen(real_tmp)) != real_tmp) return
    _bucket_rmcontents(dir, real_dir, orig, 0)
}

void _bucket_rmcontents(string scalar dir, string scalar real_dir, string scalar orig, real scalar depth)
{
    string colvector items
    string scalar base, real_child, sep
    real scalar i

    if (depth > 64) return
    sep = (c("os") == "Windows" ? char(92) : "/")
    items = dir(dir, "files", "*", 1)
    for (i = 1; i <= rows(items); i++) (void) _unlink(items[i])
    items = dir(dir, "other", "*", 1)
    for (i = 1; i <= rows(items); i++) (void) _unlink(items[i])
    items = dir(dir, "dirs", "*", 1)
    for (i = 1; i <= rows(items); i++) {
        base = pathbasename(items[i])
        if (base == "." | base == "..") continue
        if (_chdir(items[i]) != 0) continue
        real_child = pwd()
        (void) _chdir(orig)
        if (substr(real_child, -1, 1) != "/" & substr(real_child, -1, 1) != char(92)) real_child = real_child + sep
        // Never descend into symlinks pointing outside real_dir or back to an ancestor
        if (strlen(real_child) <= strlen(real_dir) | substr(real_child, 1, strlen(real_dir)) != real_dir) continue
        _bucket_rmcontents(items[i], real_child, orig, depth + 1)
    }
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
// reads it (read_config): scans the whole file, rejecting malformed lines, unclosed quotes,
// duplicate known keys, and empty values for known keys (rc 198) before uv can run.
string scalar _bucket_config(string scalar path, string scalar key)
{
    transmorphic seen
    string colvector lines
    string rowvector known
    string scalar line, trimmed, k, raw, q, tail, val, found
    real scalar fh, i, close

    if (path == "" | !fileexists(path)) return("")
    fh = _fopen(path, "r")
    if (fh < 0) {
        errprintf("cannot read the config file %s\n", _bucket_smcl(path))
        exit(198)
    }
    fclose(fh)
    known = ("endpoint", "profile", "region", "mintd_profile", "mintd_config", "mintd_endpoint_key",
        "cache", "uv", "uv_dirs", "aws_config_file", "aws_credentials_file")
    seen = asarray_create()
    found = ""
    lines = cat(path)
    for (i = 1; i <= rows(lines); i++) {
        line = lines[i]
        if (i == 1 & substr(line, 1, 3) == char(239) + char(187) + char(191)) line = substr(line, 4, .)
        if (strlen(line) > 0 & substr(line, -1, 1) == char(13)) line = substr(line, 1, strlen(line) - 1)
        trimmed = ustrltrim(line)
        if (ustrtrim(line) == "" | substr(trimmed, 1, 1) == "#") continue
        if (!ustrregexm(line, "^([A-Za-z0-9_]+)[ \t]*:(?:[ \t](.*))?$")) {
            errprintf("line %g of the config file %s is not a line key: value\n", i, _bucket_smcl(path))
            exit(198)
        }
        k = ustrregexs(1)
        raw = ustrtrim(ustrregexs(2))
        q = substr(raw, 1, 1)
        if (q == char(34) | q == char(39)) {
            close = strpos(substr(raw, 2, .), q)
            if (!close) {
                errprintf("line %g of the config file %s has a value whose quotes do not close it\n", i, _bucket_smcl(path))
                exit(198)
            }
            tail = ustrtrim(substr(raw, close + 2, .))
            if (tail != "" & substr(tail, 1, 1) != "#") {
                errprintf("line %g of the config file %s has a value whose quotes do not close it\n", i, _bucket_smcl(path))
                exit(198)
            }
            val = substr(raw, 2, close - 1)
        }
        else if (q == "#") {
            val = ""
        }
        else {
            val = ustrtrim(ustrregexra(raw, "[ \t]#.*$", ""))
        }
        if (anyof(known, k)) {
            if (asarray_contains(seen, k)) {
                errprintf("the config file %s sets %s twice\n", _bucket_smcl(path), _bucket_smcl(k))
                exit(198)
            }
            if (val == "") {
                errprintf("%s in the config file %s has no value: give one, or leave %s out\n", _bucket_smcl(k), _bucket_smcl(path), _bucket_smcl(k))
                exit(198)
            }
            asarray(seen, k, 1)
        }
        if (k == key) found = val
    }
    return(found)
}

// Resolve a varlist (varstr) against a single .dta file's columns (namelist): sets local
// select to matched column names from namelist, or local unmatched (and close) if any token
// matches nothing
void _bucket_select_one(string scalar namelist, string scalar varstr)
{
    string rowvector names, toks, picked, close
    string scalar token
    real rowvector hit
    real scalar i, j, dash, a, b

    names = tokens(namelist)
    toks = tokens(varstr)
    picked = J(1, 0, "")
    st_local("unmatched", "")
    st_local("close", "")
    st_local("select", "")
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
        if (!cols(hit)) {
            close = J(1, 0, "")
            for (j = 1; j <= cols(names); j++) {
                if (strlower(names[j]) == strlower(token) & !anyof(close, names[j])) close = close, names[j]
            }
            st_local("unmatched", token)
            st_local("close", cols(close) ? "; close names: " + invtokens(close[1..min((3, cols(close)))], ", ") : "")
            return
        }
        for (j = 1; j <= cols(hit); j++) {
            if (!anyof(picked, names[hit[j]])) picked = picked, names[hit[j]]
        }
    }
    st_local("select", invtokens(picked))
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
