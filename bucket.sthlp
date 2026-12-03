{smcl}
{* *! version 0.5.1  02dec2026}{...}
{viewerjumpto "Syntax" "bucket##syntax"}{...}
{viewerjumpto "Description" "bucket##description"}{...}
{viewerjumpto "Options" "bucket##options"}{...}
{viewerjumpto "Remarks" "bucket##remarks"}{...}
{viewerjumpto "The config file" "bucket##config"}{...}
{viewerjumpto "Examples" "bucket##examples"}{...}
{viewerjumpto "Stored results" "bucket##results"}{...}
{title:Title}

{phang}
{bf:bucket} {hline 2} Read a file, part of a Parquet file, or several files as one, from an S3 or S3-compatible bucket


{marker syntax}{...}
{title:Syntax}

{pstd}Read a whole file

{p 8 15 2}
{cmd:bucket} {cmd:"s3://}{it:bucket}{cmd:/}{it:key}{cmd:"}
[{cmd:,} {it:options}]

{pstd}Read some columns, or the rows that match a condition, of a Parquet file; or some columns
of all the {cmd:.dta}, {cmd:.parquet} and {cmd:.csv} files in a folder, as one dataset

{p 8 15 2}
{cmd:bucket} [{it:varlist}] {cmd:using} {cmd:"s3://}{it:bucket}{cmd:/}{it:key}{cmd:"}
[{cmd:,} {opt where("condition")} {it:options}]

{pstd}Read all the {cmd:.dta}, {cmd:.parquet} and {cmd:.csv} files in a folder, whole, as one dataset

{p 8 15 2}
{cmd:bucket} {cmd:"s3://}{it:bucket}{cmd:/}{it:folder}{cmd:/"}{cmd:,} {opt allfiles}
[{it:options}]

{pstd}Read the files a manifest lists, as one dataset

{p 8 15 2}
{cmd:bucket} [{it:varlist}]{cmd:,} {opt manifest(filename)}
[{opt where("condition")} {it:options}]

{pstd}Describe a Parquet file from its footer, without loading it

{p 8 15 2}
{cmd:bucket describe using} {cmd:"s3://}{it:bucket}{cmd:/}{it:key}{cmd:"}
[{cmd:,} {opt version(id)} {opt endpoint(url)} {opt profile(name)} {opt region(name)}]

{pstd}Empty the cache

{p 8 15 2}
{cmd:bucket cache clear}

{pstd}Show the settings, and where each comes from

{p 8 15 2}
{cmd:bucket settings}
[{cmd:,} {opt endpoint(url)} {opt profile(name)} {opt region(name)}]

{pstd}Show the uv that runs {cmd:bucket}'s Python part, and where it comes from

{p 8 15 2}
{cmd:bucket settings uv}

{synoptset 20}{...}
{synopthdr}
{synoptline}
{synopt:{opt where(condition)}}keep the rows of a Parquet file that match a SQL condition{p_end}
{synopt:{opt allfiles}}read all the {cmd:.dta}, {cmd:.parquet} and {cmd:.csv} files in a folder as one dataset{p_end}
{synopt:{opt manifest(filename)}}read the files listed in {it:filename} as one dataset{p_end}
{synopt:{opth gen:erate(newvar)}}name the variable that says which file each row came from; default {cmd:_source}{p_end}
{synopt:{opt version(id)}}read that S3 version of the file, not the latest{p_end}
{synopt:{opt md5(hash)}}check that the file has this md5{p_end}
{synopt:{opt cache}}keep what is read in the cache, or read it from there{p_end}
{synopt:{opt endpoint(url)}}S3-compatible endpoint, such as {cmd:https://s3.wasabisys.com}{p_end}
{synopt:{opt profile(name)}}AWS profile from {cmd:~/.aws/config} or {cmd:~/.aws/credentials}{p_end}
{synopt:{opt region(name)}}AWS region{p_end}
{synopt:{opt clear}}replace the data in memory, even though the current data have not been saved{p_end}
{synoptline}


{marker description}{...}
{title:Description}

{pstd}
{cmd:bucket} reads a file from an S3 bucket (AWS S3, Wasabi, MinIO or any
S3-compatible store) into Stata. It loads files by extension:

{p2colset 9 22 24 2}{...}
{p2col:{cmd:.dta}}{helpb use}{p_end}
{p2col:{cmd:.parquet}}{cmd:import parquet} (StataNow); otherwise {cmd:pq use}
from the {cmd:pq} package ({stata ssc install pq}){p_end}
{p2col:{cmd:.csv}}{helpb import delimited}{p_end}
{p2colreset}{...}

{pstd}
{bf:Part of a Parquet file.} With a {it:varlist}, {opt where()} or both,
{cmd:bucket} fetches only what it needs from a Parquet file: its footer (an
index of the file), the columns in {it:varlist} (and those {opt where()}
names), and only the row groups whose statistics show they can hold matching
rows. Rows that do not match are dropped before the data reach Stata. With no
{it:varlist}, all columns are kept. If no row matches, you get an empty dataset
that still has the columns.

{pstd}
For a {cmd:.dta} file, a {it:varlist} is passed to {cmd:use} {it:varlist}
{cmd:using}, which saves memory but not download time; {opt where()} is an
error. A CSV file is always read whole, so a {it:varlist} and {opt where()}
are errors.

{pstd}
{bf:Folders.} If the path is a folder (it ends in {cmd:/}, or no file has
exactly that name but files sit under it), {cmd:bucket} loads the folder's file
if it holds only one. If it holds several, {cmd:bucket} reads nothing, lists them
with their sizes, their total size and how to read part of the largest Parquet
file, and exits with return code 198. Click a file in the list to
run {cmd:bucket} on it with the same {it:varlist} and options. A file whose name
holds a double quote, a left single quote, a dollar sign, a backslash, a brace
or a control character is listed with no link, since Stata would not run its
path as typed.

{pstd}
{bf:Several files as one.} With a {it:varlist}, {opt where()} or
{opt allfiles}, a folder's {cmd:.dta}, {cmd:.parquet} and {cmd:.csv} files (in
its subfolders too) are read as one dataset instead. Each file is read at the
S3 version {cmd:bucket} saw when it looked it up. Their columns are matched by
name; a column a file lacks is missing for its rows, and a name in
{it:varlist} must be a column of at least one file. A variable {cmd:_source}
(or the one {opt generate()} names) holds each row's S3 key. Files of other
types, and Parquet files with no columns, are left out, with a line that says
so. To read a given list of files, each at a given version, use
{opt manifest()}.

{phang2}o{space 2}The Parquet files are read in one query: only what each needs
is fetched, as for one file.{p_end}
{phang2}o{space 2}Each {cmd:.dta} and CSV file is downloaded whole (and, with
{opt cache}, kept in the cache), loaded on its own, with {it:varlist} applied
({cmd:use} {it:varlist} {cmd:using} for a {cmd:.dta} file), and appended. In
Stata 16 or newer they are appended in a frame of their own, which then takes
the place of the frame in use, so the data in memory are never copied, and are
left as they were if a file cannot be read. Before Stata 16 the data in memory
are preserved (a copy, on disk) while the files are appended.{p_end}
{phang2}o{space 2}{opt where()} is SQL, for Parquet files only: with {cmd:.dta}
or CSV files among those read, it is an error (return code 198) that names them.
Read them with a {it:varlist}, then use {helpb keep} {cmd:if}.{p_end}

{pstd}
{cmd:bucket} prints a line for each column read whose type differs between the
files, with the type it is read as, and a line for each column some files lack.
A column that is numeric in some files and a string in others is read as a
string in all, so no value is lost: each number becomes the shortest text that
reads back as the same number ({cmd:1234567890123}, {cmd:.1}); a missing value
{cmd:.} becomes {cmd:""}, and {cmd:.a} to {cmd:.z} stay as they are. A date
becomes its number as text. Use {helpb destring} to turn such a column back into
numbers.

{pstd}
{bf:Labels.} Files are appended in order, the Parquet files first, so labels
follow {helpb append}'s rules: a variable keeps the variable label, display
format and value label of the first file that has it, and when two files define
a value label of the same name, the first file's definition is kept whole and
the later ones are dropped. A column read as a string loses its value label.
Check {helpb label list} when the files may label values differently.

{pstd}
{bf:Describe.} {cmd:bucket describe using} shows a Parquet file's columns, their
types in the file and in Stata, its number of rows and row groups, and its size,
from the file's footer alone: no data are fetched or loaded, and the data in
memory are left alone. On a folder, it lists the files; click one to describe it.

{pstd}
{bf:Before loading,} {cmd:bucket} prints how many rows and columns are coming
and about how much memory they take in Stata, for example
{cmd:(loading 7,280,346 rows of 5 columns, about 939.2 MB in Stata)}.

{pstd}
{bf:64-bit integers.} Stata's {cmd:import parquet} would load a 64-bit integer
column that holds any value outside a {cmd:long} as hexadecimal text (3000000000
as {cmd:b2d05e00}). {cmd:bucket} loads such a column as a {cmd:double} when every
value is within 2^53 of 0, which a double holds exactly, and otherwise as
decimal text, and prints a line naming the columns it converted.

{pstd}
{bf:The version read.} {cmd:bucket} reads the exact version of the file it
looked up, even if someone replaces the file while it reads. In a bucket
without versions, a file replaced mid-read is an error, not a mix of two files.
With {opt version()}, it reads the version you name instead of the latest.

{pstd}
{bf:The cache.} With {opt cache}, {cmd:bucket} keeps each file it downloads,
and reads it from there the next time the same version is asked for. See
{it:{help bucket##cache:The cache}} below.

{pstd}
After a load, {cmd:bucket} prints one line for the log: the file (or folder),
its size, how much was fetched when only part of it was read, the version read
if the bucket keeps versions, and whether it came from the cache:

{phang2}{txt}bucket: s3://my-bucket/data/x.parquet (877.0 MB file, fetched 41.3 MB, 3 of 41 columns, S3 version 3HL4kqtJlcpXroDTDmJ2rmSdB6Gq9rL2){p_end}
{phang2}{txt}bucket: s3://my-bucket/data/x.dta (191.8 KB, S3 version 3HL4kqtJlcpXroDTDmJ2rmSdB6Gq9rL2, from the cache){p_end}


{marker options}{...}
{title:Options}

{phang}
{opt where(condition)} keeps the rows of a Parquet file for which
{it:condition} is true. {it:condition} is SQL, as in DuckDB, not Stata's
{cmd:if}: write {cmd:=} for equality, put text in single quotes, and join
conditions with {cmd:and} and {cmd:or}. For example,
{cmd:where("state = 'CT' and year >= 2020")}, or with Stata's habits written as
SQL: {cmd:where("state IN ('CT', 'NY')")} for {cmd:inlist(state, "CT", "NY")},
and {cmd:where("day >= DATE '2007-01-01'")} for {cmd:day >= td(01jan2007)}.
When {opt where()} fails, {cmd:bucket} shows DuckDB's message, with the column
name it suggests if any, and a hint above it when the condition looks like
Stata's. Enclose the condition in double
quotes, or in compound quotes {cmd:`"}...{cmd:"'} when it holds double quotes
itself (SQL uses them around column names, as in {cmd:"zip code" is null}).

{pmore}
{bf:Missing values follow SQL, not Stata.} A comparison with a missing value
(NULL) is never true. So {cmd:where("x > 5")} drops the rows where {cmd:x} is
missing, whereas Stata's {cmd:if x > 5} keeps them (in Stata, missing is larger
than any number), and {cmd:where("x != 5")} drops them too. Use
{cmd:x IS NULL} or {cmd:x IS NOT NULL} to select them.

{pmore}
A {it:varlist} works as in Stata: {cmd:x*} and {cmd:x?} match column names, and
{cmd:a-b} names the columns from {cmd:a} to {cmd:b} in the file's order. A name
the file does not have is an error that lists the closest names it has.

{phang}
{opt allfiles} reads all the {cmd:.dta}, {cmd:.parquet} and {cmd:.csv} files in
a folder whole, as one dataset, with a variable {cmd:_source}; see
{it:Several files as one} above. A {it:varlist} or {opt where()} on a folder
reads them as one without it.

{phang}
{opth generate(newvar)} names the variable that holds each row's S3 key in a
read of a folder or a manifest, as {helpb append}'s {opt generate()} names the
one it adds; the default is {cmd:_source}. A column of that name in any of the
files is an error (return code 110; in Parquet files, whatever its case). A
path that is one file, or a folder that holds only one, gets no such
variable.

{phang}
{opt manifest(filename)} reads the {cmd:.dta}, {cmd:.parquet} and {cmd:.csv}
files that {it:filename}, a text file, lists, as one dataset with a variable
{cmd:_source}; see {it:Several files as one} above. Each line is one
file: its {cmd:s3://} path, then, if you want, a tab and its S3 version, then a
tab and its md5. Blank lines and lines that start with {cmd:#} are skipped. A
file with a version is read at that version (and, with {opt cache}, from the
cache with no call to S3); without one, its latest version is read. An md5 is
checked whenever a file is read whole: always for a {cmd:.dta} or CSV file, and
for a Parquet file when there is no {it:varlist} or {opt where()}, since then
only part of it is fetched. A relative {it:filename} is
in the working folder. With {opt manifest()}, do not give a path, nor
{opt version()} or {opt md5()}. For example, a manifest of two files, the first at a given version:

        {cmd:# two years}
        {cmd:s3://my-bucket/data/y2020.parquet}{it:<tab>}{cmd:3HL4kqtJlcpXroDTDmJ2rmSdB6Gq9rL2}
        {cmd:s3://my-bucket/data/y2021.parquet}

{phang}
{opt version(id)} reads S3 version {it:id} of the file, as S3 names it, instead
of the latest version. The path must be a file, not a folder. A version that
does not exist (or a bucket that does not keep versions) gives return code 601.

{phang}
{opt md5(hash)} checks the file after it downloads: {it:hash} is the 32
hexadecimal digits of the file's md5. If the file's md5 differs, {cmd:bucket}
deletes the file, caches nothing, leaves the data in memory alone and exits
with return code 639. A file read from the cache is checked too. {opt md5()}
needs a whole file, so it cannot go with a {it:varlist} or {opt where()} on a
Parquet file. For a file uploaded in one part (not a multipart upload), S3's
ETag is its md5; an ETag that contains a {cmd:-} is not.

{phang}
{opt cache} keeps the file in the cache after it downloads, or the part of it
read, and reads it from the cache, with no download, when the same version (and
the same {it:varlist} and {opt where()}) is asked for again. See
{it:{help bucket##cache:The cache}}.

{phang}
{opt endpoint(url)} sets the endpoint of an S3-compatible service, for example
{cmd:endpoint(https://s3.wasabisys.com)} for Wasabi or
{cmd:endpoint(http://localhost:9000)} for MinIO. Leave it out for AWS S3, when
your AWS profile sets {cmd:endpoint_url}, to use mintd's settings (see
{it:{help bucket##credentials:Credentials}}), or to use the one in
{it:{help bucket##config:the config file}}.

{phang}
{opt profile(name)} uses the named AWS profile instead of the default
credentials.

{phang}
{opt region(name)} sets the AWS region, overriding the profile's.

{pstd}
These three options override the same settings made any other way: see
{it:{help bucket##config:The config file}}.

{phang}
{opt clear} works as in {helpb use}: without it, {cmd:bucket} refuses to replace
data in memory that have changed since they were last saved. It checks that
before anything else, so offline too. {cmd:bucket describe} needs no
{opt clear}, as it loads nothing.


{marker remarks}{...}
{title:Remarks}

{pstd}
{bf:Setup: uv.} {cmd:bucket} does its S3 work in a Python script,
{cmd:bucket_script}, that {browse "https://docs.astral.sh/uv/":uv} runs. Install
uv once; {cmd:bucket} needs nothing else: no {cmd:python set exec}, no pip. The
first time it runs on a computer, uv downloads a suitable Python and the
packages pinned in {cmd:bucket_script.lock}, which needs the internet and can
take a minute; later runs reuse them. {cmd:bucket} prints a note until that
first run has worked, so a slow first run does not look like a hang.

{pstd}
{cmd:bucket} looks for uv in the global macro or environment variable
{cmd:BUCKET_UV} if set, then at {cmd:uv} in the config file, then on the
{cmd:PATH}, then in the folders {cmd:uv_dirs} names, by default where uv's
installers put it ({cmd:~/.local/bin}, {cmd:/opt/homebrew/bin} and
{cmd:/usr/local/bin}; on Windows {cmd:%USERPROFILE%\.local\bin}). Stata started
from the macOS Dock does not see your shell's {cmd:PATH}; if uv is somewhere
else, put its path in the config file, or add a line such as
{cmd:global BUCKET_UV "/path/to/uv"} to your {help profile}.

{marker credentials}{...}
{pstd}
{bf:mintd's settings.} If no endpoint and no profile are set (by
{opt endpoint()} or {opt profile()}, or in {it:{help bucket##config:the config file}}
or its globals and environment variables), and you have not chosen credentials
or an endpoint in the environment ({cmd:AWS_PROFILE}, {cmd:AWS_DEFAULT_PROFILE},
{cmd:AWS_ACCESS_KEY_ID}, {cmd:AWS_ENDPOINT_URL}), {cmd:bucket} uses mintd's
settings when mintd is set up on the computer: the endpoint in mintd's config
({cmd:~/.config/mintd/config.yaml}, or {cmd:$MINTD_CONFIG_DIR/config.yaml}; key
{cmd:storage_endpoint}) and the {cmd:[mintd]} AWS profile. The config file can
change each of these ({cmd:mintd_config}, {cmd:mintd_endpoint_key},
{cmd:mintd_profile}). So with mintd set up, a file on mintd's endpoint needs no options:

{phang2}{cmd:. bucket "s3://my-bucket/firms/firms.parquet", clear}{p_end}

{pstd}
Set either an endpoint or a profile to choose for yourself; mintd's keys are
then never used with an endpoint you chose.

{pstd}
{bf:Credentials.} {cmd:bucket} uses boto3's standard credential chain:
environment variables ({cmd:AWS_ACCESS_KEY_ID}, {cmd:AWS_SECRET_ACCESS_KEY},
{cmd:AWS_PROFILE}), profiles in {cmd:~/.aws/credentials} and
{cmd:~/.aws/config}, AWS SSO (after {cmd:aws sso login}), and instance roles.

{pstd}
Instead of typing {cmd:endpoint()} every time, you can set the endpoint once in
the profile, in {cmd:~/.aws/config}:

        {cmd:[profile wasabi]}
        {cmd:endpoint_url = https://s3.wasabisys.com}

{pstd}
Then {cmd:bucket "s3://my-bucket/x.dta", profile(wasabi)} reads from Wasabi. An
{cmd:endpoint()} option overrides the profile's {cmd:endpoint_url}.

{pstd}
{bf:Temporary files.} {cmd:bucket} downloads to a path that mirrors where the
file came from, {it:tmpdir}{cmd:/bucket-}{it:run}{cmd:/}{it:bucket}{cmd:/}{it:key},
so {cmd:c(filename)}, {cmd:describe} and error messages name the source. Each
run has its own folder, readable by you only, deleted when {cmd:bucket} ends,
whether it succeeded or failed. On Windows, the middle of a long key is shortened to keep the path under
260 characters; the file name is kept.

{marker cache}{...}
{pstd}
{bf:The cache.} With {opt cache}, {cmd:bucket} keeps whole files it downloads
in a cache folder, one file for each bucket, key and S3 version, and reads a
cached version without downloading it again. The cache folder is
{cmd:~/.cache/bucket}; on Windows, {cmd:%LOCALAPPDATA%\bucket} (for example
{cmd:C:\Users\you\AppData\Local\bucket}). To use another folder, set
{cmd:cache} in {it:{help bucket##config:the config file}}, or the global macro or
environment variable {cmd:BUCKET_CACHE}, for example in your {help profile}:

        {cmd:global BUCKET_CACHE "/Volumes/data/bucket-cache"}

{pstd}
Part of a Parquet file, read with a {it:varlist} or {opt where()}, is cached
too, one for each version, {it:varlist} and {opt where()}; so is a set of
several files read as one. A {cmd:.dta} file read with a {it:varlist} is
downloaded whole, and cached whole. Something is cached only when its S3
version is known, so never from a bucket that does not keep versions. With
{opt version()} (or a manifest that gives each version), a cached file is read
with no call to S3 at all. Without it, {cmd:bucket} asks S3 which version is
the latest, then reads that version from the cache if it is there.

{pstd}
Inside the cache folder, each file sits at
{it:id}{cmd:/}{it:bucket}{cmd:/}{it:key}, where {it:id} stands for the bucket,
key and version, so {cmd:c(filename)} still names the source. A download goes
to a temporary name beside it and takes the file's name only once it is whole
(and matches {opt md5()}), so a crash, or two Stata sessions reading the same
file at once, never leave a partial file that a later read would load.
Cached files are read-only, so {cmd:save, replace} cannot overwrite one, and
only you can read them.

{pstd}
{cmd:bucket cache clear} deletes everything {cmd:bucket} has put in the cache
folder, and nothing else that is in it, and reports how much it deleted. To
see where the cache is, type {cmd:bucket settings}.

{pstd}
{bf:Errors.} Failures print one line and exit with a nonzero return code:

{p2colset 9 16 18 2}{...}
{p2col:4}the data in memory have changed and {cmd:clear} was not given{p_end}
{p2col:110}the files read as one have a column {cmd:_source} already (or the
one {opt generate()} names){p_end}
{p2col:111}a column in {it:varlist} or {opt where()} is not in the file, or in
any of the files read as one (with the closest names they have){p_end}
{p2col:198}a path that is not {cmd:s3://}{it:bucket}{cmd:/}{it:key}, a bad
endpoint, a bad {opt where()} (with DuckDB's message), {opt where()} with
{cmd:.dta} or CSV files among several, a bad manifest, a bad config file or a
bad value in it (the message names the key and the file), a file type
{cmd:bucket} does not read, or a folder that holds several files{p_end}
{p2col:199}uv is missing, {cmd:BUCKET_UV} or the config file's {cmd:uv} names no
file, or uv could not set up Python (its messages are shown); or there is no
Parquet reader{p_end}
{p2col:601}no such file, folder, bucket, S3 version or manifest{p_end}
{p2col:610}the file is not in the format its name says{p_end}
{p2col:639}the file does not match {opt md5()}, or its md5 in the manifest; it
was deleted{p_end}
{p2col:672}access denied; an AWS profile that is not found; credentials that are
missing, wrong or expired; or a file replaced while it was read{p_end}
{p2col:677}the endpoint could not be reached{p_end}
{p2col:909}not enough memory to load the data: read fewer columns or rows, or
raise {helpb memory:max_memory}{p_end}
{p2colreset}{...}

{pstd}
When several files are read as one and loading one of them fails, the data in
memory are left as they were: in Stata 16 or newer they were never touched,
and before Stata 16 they are restored.


{marker config}{...}
{title:The config file}

{pstd}
A config file can change each of {cmd:bucket}'s defaults. It is
{cmd:~/.config/bucket/config.yaml} (on Windows,
{cmd:%APPDATA%\bucket\config.yaml}); the global macro or environment variable
{cmd:BUCKET_CONFIG} names another. If it is not there, {cmd:bucket} uses its
defaults and says nothing. It is flat YAML, a line {it:key}{cmd:: }{it:value}
for each setting, as in mintd's config:

        {cmd:# ~/.config/bucket/config.yaml}
        {cmd:endpoint: https://s3.wasabisys.com}
        {cmd:profile: wasabi}
        {cmd:cache: /Volumes/data/bucket-cache}
        {cmd:uv: /opt/tools/uv}

{pstd}
A value may be in quotes, single or double, and is then taken as it is between
them (a backslash is kept as typed). A {cmd:#} at the start of a line, or after
a space, starts a comment. A {cmd:~} at the start of a path is your home folder
(on Windows, {cmd:%USERPROFILE%}). A key {cmd:bucket} does not know is ignored,
with a warning; a value that is not one the key can take, a key given twice,
or a line that is not {it:key}{cmd:: }{it:value} is an error (return code 198)
that names the key, or the line, and the file.

{pstd}
Each setting comes from the first of these that sets it: an option
({opt endpoint()}, {opt profile()}, {opt region()}); a Stata global named
{cmd:BUCKET_} and the key in capitals ({cmd:global BUCKET_REGION us-east-2}); the
environment variable of that name; the config file; {cmd:bucket}'s default. A
few keys also follow the environment variables of mintd and of the AWS tools,
after {cmd:BUCKET_}{it:KEY}, as shown below.

{synoptset 22}{...}
{p2col 5 27 29 2:Key}Default{p_end}
{synoptline}
{synopt:{cmd:endpoint}}mintd's endpoint, if no profile is set either (see
{it:{help bucket##credentials:mintd's settings}}); else none: the profile's
{cmd:endpoint_url}, else AWS S3{p_end}
{synopt:{cmd:profile}}mintd's profile, if no endpoint is set either; else none:
the AWS default credentials{p_end}
{synopt:{cmd:region}}none: the profile's region, else AWS's{p_end}
{synopt:{cmd:mintd_config}}mintd's config: {cmd:$MINTD_CONFIG_DIR/config.yaml}
(environment variable {cmd:MINTD_CONFIG_DIR}), else
{cmd:~/.config/mintd/config.yaml}{p_end}
{synopt:{cmd:mintd_endpoint_key}}{cmd:storage_endpoint}, the key in mintd's
config that holds its endpoint{p_end}
{synopt:{cmd:mintd_profile}}{cmd:mintd}, the AWS profile used with mintd's
endpoint, if the credentials file has it{p_end}
{synopt:{cmd:cache}}{cmd:~/.cache/bucket} (Windows: {cmd:%LOCALAPPDATA%\bucket}){p_end}
{synopt:{cmd:uv}}uv on the {cmd:PATH}, else in {cmd:uv_dirs}{p_end}
{synopt:{cmd:uv_dirs}}{cmd:~/.local/bin:/opt/homebrew/bin:/usr/local/bin}
(Windows: {cmd:~/.local/bin}); folders separated as in {cmd:PATH}, by {cmd::}
({cmd:;} on Windows){p_end}
{synopt:{cmd:aws_config_file}}environment variable {cmd:AWS_CONFIG_FILE}, else
{cmd:~/.aws/config}{p_end}
{synopt:{cmd:aws_credentials_file}}environment variable
{cmd:AWS_SHARED_CREDENTIALS_FILE}, else {cmd:~/.aws/credentials}{p_end}
{synoptline}

{pstd}
An endpoint or a profile set anywhere turns mintd's settings off for both, so
mintd's keys never go to an endpoint you chose.

{pstd}
{cmd:bucket settings uv} shows only the uv {cmd:bucket} runs its Python part
with, and where it came from ({cmd:global BUCKET_UV},
{cmd:environment variable BUCKET_UV}, {cmd:config file}, {cmd:PATH} or
{cmd:uv_dirs}), with no Python run, and returns them in {cmd:r(uv)} and
{cmd:r(from)}, and the config file in {cmd:r(config)}. Other commands that run
a Python part with uv, such as {cmd:mintd use}, use it, so uv set once for
{cmd:bucket} is found by them too.

{pstd}
{cmd:bucket settings} shows each setting's value and where it came from:
option, global, environment variable, config file or default. It shows no
secrets: the credentials files are named, never read out, and an endpoint is
shown without any user, password or query its URL holds. For example:

        {txt}config file: /Users/you/.config/bucket/config.yaml (default)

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


{marker examples}{...}
{title:Examples}

{pstd}Most of these examples read a made-up dataset of firms, with columns such as
{cmd:id}, {cmd:state} and {cmd:year}, from a bucket called {cmd:my-bucket}:
{cmd:firms/firms.dta}, {cmd:firms/firms.parquet}, and two folders,
{cmd:firms/yearly/} (a Parquet file for each year) and {cmd:firms/monthly/} (a
{cmd:.dta} file for each month).

{pstd}A {cmd:.dta} file, with mintd set up{p_end}
{phang2}{cmd:. bucket "s3://my-bucket/firms/firms.dta", clear}{p_end}

{pstd}A Parquet file on Wasabi{p_end}
{phang2}{cmd:. bucket "s3://my-bucket/firms/firms.parquet", endpoint(https://s3.wasabisys.com) profile(wasabi) clear}{p_end}

{pstd}Three columns of it, and only the rows from 2020 on{p_end}
{phang2}{cmd:. bucket id state year using "s3://my-bucket/firms/firms.parquet", where("year >= 2020") clear}{p_end}

{pstd}Its columns and their types first, without loading it{p_end}
{phang2}{cmd:. bucket describe using "s3://my-bucket/firms/firms.parquet"}{p_end}

{pstd}One column of all the Parquet files in a folder, as one dataset, with {cmd:_source}{p_end}
{phang2}{cmd:. bucket state using "s3://my-bucket/firms/yearly/", clear}{p_end}

{pstd}All of them, whole, with the file each row came from in a variable {cmd:file}{p_end}
{phang2}{cmd:. bucket "s3://my-bucket/firms/yearly/", allfiles generate(file) clear}{p_end}

{pstd}All the {cmd:.dta} files of a folder, whole, as one dataset; then two of their columns{p_end}
{phang2}{cmd:. bucket "s3://my-bucket/firms/monthly/", allfiles clear}{p_end}
{phang2}{cmd:. bucket employees year using "s3://my-bucket/firms/monthly/", clear}{p_end}

{pstd}The files a manifest lists, each at its version{p_end}
{phang2}{cmd:. bucket id state, manifest(files.txt) where("year >= 2020") clear}{p_end}

{pstd}A folder: loads its file if it holds one, lists them if it holds several{p_end}
{phang2}{cmd:. bucket "s3://my-bucket/firms/monthly/", endpoint(https://s3.wasabisys.com) profile(wasabi)}{p_end}

{pstd}A pinned version, checked against its md5 and kept in the cache; run again, it loads from the cache{p_end}
{phang2}{cmd:. bucket "s3://my-bucket/firms/firms.dta", version(3HL4kqtJlcpXroDTDmJ2rmSdB6Gq9rL2) md5(9e107d9d372bb6826bd81d3542a419d6) cache clear}{p_end}

{pstd}Empty the cache{p_end}
{phang2}{cmd:. bucket cache clear}{p_end}

{pstd}The settings, and where each comes from{p_end}
{phang2}{cmd:. bucket settings}{p_end}

{pstd}The uv {cmd:bucket} uses, and where it comes from{p_end}
{phang2}{cmd:. bucket settings uv}{p_end}

{pstd}AWS S3 with the default credentials{p_end}
{phang2}{cmd:. bucket "s3://my-bucket/survey 2024/responses.csv", clear}{p_end}


{marker results}{...}
{title:Stored results}

{pstd}
{cmd:bucket} stores the following in {cmd:r()}:

{synoptset 20 tabbed}{...}
{p2col 5 20 24 2: Scalars}{p_end}
{synopt:{cmd:r(size)}}size of the file, in bytes (of all the files, for several){p_end}
{synopt:{cmd:r(fetched)}}bytes fetched: the size for a whole file, less for part of a Parquet file, 0 from the cache{p_end}
{synopt:{cmd:r(cached)}}1 if the data were read from the cache, else 0{p_end}
{synopt:{cmd:r(nfiles)}}number of files read{p_end}

{p2col 5 20 24 2: Macros}{p_end}
{synopt:{cmd:r(url)}}{cmd:s3://} path of the file (or folder) read; empty for a manifest{p_end}
{synopt:{cmd:r(version_id)}}S3 version of the file read; empty when the bucket
does not keep versions, and for several files{p_end}
{synopt:{cmd:r(path)}}the local file: in the cache with {opt cache},
otherwise the temporary file loaded, which {cmd:bucket} has already deleted;
empty when several files read as one include {cmd:.dta} or CSV files{p_end}

{pstd}
{cmd:bucket describe} stores {cmd:r(url)}, {cmd:r(size)}, {cmd:r(fetched)} and
{cmd:r(version_id)}, and:

{synoptset 20 tabbed}{...}
{p2col 5 20 24 2: Scalars}{p_end}
{synopt:{cmd:r(N)}}number of rows{p_end}
{synopt:{cmd:r(k)}}number of columns{p_end}

{p2col 5 20 24 2: Macros}{p_end}
{synopt:{cmd:r(varlist)}}the columns' names{p_end}

{pstd}
{cmd:bucket settings uv} stores the following in {cmd:r()}:

{synoptset 20 tabbed}{...}
{p2col 5 20 24 2: Macros}{p_end}
{synopt:{cmd:r(uv)}}the uv {cmd:bucket} runs{p_end}
{synopt:{cmd:r(from)}}where it came from{p_end}
{synopt:{cmd:r(config)}}{cmd:bucket}'s config file{p_end}
