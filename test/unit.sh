#!/usr/bin/env bash
# shellcheck shell=bash
# Unit tests for vdl's pure helper functions (lib/vdl/helpers.sh).
# No network, no stubs needed.
#
# Run: bash test/unit.sh

set -u

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
pass=0
fail=0

NO_COLOR=1
# shellcheck source=lib/vdl/ui.sh
source "$root/lib/vdl/ui.sh"
# shellcheck source=lib/vdl/helpers.sh
source "$root/lib/vdl/helpers.sh"
# shellcheck source=lib/vdl/gallery.sh
source "$root/lib/vdl/gallery.sh"
# shellcheck source=lib/vdl/report.sh
source "$root/lib/vdl/report.sh"

ok()  { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); printf 'FAIL: %s\n' "$*" >&2; }

expect_eq() { # label actual expected
    if [[ $2 == "$3" ]]; then
        ok
    else
        bad "$1: got '$2', want '$3'"
    fi
}

expect_fail_fn() { # label function args...
    local label=$1
    shift
    if "$@" >/dev/null 2>&1; then
        bad "$label: expected failure"
    else
        ok
    fi
}

audio=0

# --- normalize_speed --------------------------------------------------------
expect_eq "normalize 1M"    "$(normalize_speed 1M)"   1048576
expect_eq "normalize 500K"  "$(normalize_speed 500K)" 512000
expect_eq "normalize 1.5M"  "$(normalize_speed 1.5M)" 1572864
expect_eq "normalize 1G"    "$(normalize_speed 1G)"   1073741824
expect_eq "normalize 100"   "$(normalize_speed 100)"  100
expect_eq "normalize 0"     "$(normalize_speed 0)"    0
expect_fail_fn "normalize rejects bare fraction" normalize_speed 1.5
expect_fail_fn "normalize rejects T unit"        normalize_speed 1T
expect_fail_fn "normalize rejects garbage"       normalize_speed abc
expect_fail_fn "normalize rejects empty"         normalize_speed ''

# --- sanitize_title ---------------------------------------------------------
expect_eq "sanitize invalid chars" "$(sanitize_title 'a/b:c?d*e')" 'a⧸b：c？d＊e'
expect_eq "sanitize strips trailing" "$(sanitize_title 'x.. ')" 'x'
expect_eq "sanitize keeps plain"     "$(sanitize_title 'My Album')" 'My Album'

# --- normalize_quality ------------------------------------------------------
expect_eq "quality 2k"    "$(normalize_quality 2k)"    1440
expect_eq "quality 4k"    "$(normalize_quality 4k)"    2160
expect_eq "quality 8k"    "$(normalize_quality 8k)"    4320
expect_eq "quality 720"   "$(normalize_quality 720)"   720
expect_eq "quality 1080p" "$(normalize_quality 1080p)" 1080
expect_fail_fn "quality rejects 0"   normalize_quality 0
expect_fail_fn "quality rejects abc" normalize_quality abc

# --- url_filename -----------------------------------------------------------
expect_eq "filename strips query/hash" "$(url_filename 'https://h/p/x.jpg?q=1#f')" 'x.jpg'
expect_eq "filename plain"             "$(url_filename 'https://h/f.zip')" 'f.zip'
expect_fail_fn "filename none for bare host" url_filename 'https://h/'
expect_fail_fn "filename none for dot"       url_filename 'https://h/.'

# ?filename= / ?file= query parameters (file hosts name downloads there).
expect_eq "filename from ?filename="      "$(url_filename 'https://h/dl?data=AAA&filename=Show.S01E01.1080p.mkv')" 'Show.S01E01.1080p.mkv'
expect_eq "filename from ?file="          "$(url_filename 'https://h/dl?file=movie.mp4')" 'movie.mp4'
expect_eq "filename percent-decoded"      "$(url_filename 'https://h/dl?filename=has%20space.txt')" 'has space.txt'
expect_eq "filename keeps literal %%"     "$(url_filename 'https://h/dl?filename=50%off.zip')" '50%off.zip'
expect_eq "filename trailing literal %%"  "$(url_filename 'https://h/dl?filename=Movie.100%.mkv')" 'Movie.100%.mkv'
expect_eq "filename doubled %%25"         "$(url_filename 'https://h/dl?filename=100%25.done.zip')" '100%.done.zip'
expect_eq "filename stops at &"           "$(url_filename 'https://h/dl?token=1&filename=ok.zip&exp=2')" 'ok.zip'
expect_eq "filename strips %2F dirs"       "$(url_filename 'https://h/dl?filename=..%2F..%2Fetc%2Fpasswd')" 'passwd'
# A newline (encoded or literal) must never leak into a name: it would split
# the line-oriented run manifest.
expect_fail_fn "filename rejects %0A"     url_filename 'https://h/dl?filename=evil%0Amyfile.zip'
expect_fail_fn "filename rejects raw newline" url_filename $'https://h/dl?filename=evil\nmyfile.zip'
expect_fail_fn "filename rejects dot-dot"  url_filename 'https://h/dl?filename=%2e%2e'
# A literal backslash is data, not a printf escape: \c must not truncate the
# name to just its first character (the backslash is then treated as a path
# separator, which is the traversal guard, so only the tail survives).
expect_eq "filename not truncated by backslash-c" \
    "$(url_filename 'https://h/dl?filename=x\cy.zip')" 'cy.zip'

# --- url_is_direct ----------------------------------------------------------
assert_direct() { # label url expected(0=direct, 1=media)
    local label=$1 url=$2 want=$3
    local got=1
    url_is_direct "$url" && got=0
    if (( got == want )); then
        ok
    else
        bad "$label"
    fi
}

assert_direct "tgz direct"    'https://h/f.tgz'      0
assert_direct "tar.gz direct" 'https://h/f.tar.gz'   0
assert_direct "zip direct"    'https://h/f.zip'      0
assert_direct "jpg direct"    'https://h/f.jpg'      0
assert_direct "torrent direct" 'https://h/f.torrent' 0
assert_direct "magnet direct" 'magnet:?xt=urn:btih:abc' 0
assert_direct "dat direct"    'https://h/1Gb.dat' 0
assert_direct "test direct"   'https://h/speed.test' 0

audio=0
assert_direct "mp4 direct in video mode" 'https://h/f.mp4' 0
audio=1
assert_direct "mp4 media in audio mode"  'https://h/f.mp4' 1

audio=0
assert_direct "bare page is media" 'https://h/page'   1
assert_direct "html is media"      'https://h/f.html' 1
assert_direct "txt is media"       'https://h/f.txt'  1

# --- url_is_gallery_host ----------------------------------------------------
assert_gallery() { # label url expected(0=gallery, 1=not)
    local label=$1 url=$2 want=$3
    local got=1
    url_is_gallery_host "$url" && got=0
    if (( got == want )); then
        ok
    else
        bad "$label"
    fi
}

assert_gallery "gofile folder"    'https://gofile.io/d/abc' 0
assert_gallery "gofile uppercase" 'https://GOFILE.IO/d/abc' 0
assert_gallery "gofile port"      'https://gofile.io:443/d/abc' 0
assert_gallery "gofile root"      'https://gofile.io/' 1
assert_gallery "pixeldrain user"  'https://pixeldrain.com/u/abc' 0
assert_gallery "pixeldrain list"  'https://pixeldrain.com/l/abc' 0
assert_gallery "pixeldrain api"   'https://pixeldrain.com/api/file/abc' 0
assert_gallery "pixeldrain root"  'https://pixeldrain.com/' 1
assert_gallery "cyberfile"        'https://cyberfile.me/abc' 0
assert_gallery "filester"         'https://filester.me/d/abc' 0
assert_gallery "catbox album"     'https://catbox.moe/c/abc' 0
assert_gallery "catbox file"      'https://catbox.moe/abc.jpg' 1
assert_gallery "imgbox gallery"   'https://imgbox.com/g/abcdefghij' 0
assert_gallery "imgbox root"      'https://imgbox.com/' 1
assert_gallery "imagebam gallery" 'https://imagebam.com/gallery/abc' 0
assert_gallery "imagebam view"    'https://imagebam.com/view/abc' 0
assert_gallery "imagebam image"   'https://imagebam.com/image/abc' 1
assert_gallery "imagepond"        'https://imagepond.net/a/abc' 0
assert_gallery "ordinary site"    'https://example.com/watch?v=abc' 1
assert_gallery "video site"       'https://youtube.com/watch?v=abc' 1
assert_gallery "non-url"          'not-a-url' 1

# --- ui_run_progress hides zero-progress phases ------------------------------
direct_ok=0 direct_fail=0 media_ok=0 media_fail=0
gallery_ok=0 gallery_fail=0 img_ok=0 img_fail=0
direct=() media=(u) gallery=() img_urls=()
quiet=0
expect_eq "progress hides 0-done phases" "$(ui_run_progress)" ''
media_ok=1
expect_eq "progress prints after completed work" "$(ui_run_progress)" '  Run  1/1'
media_fail=1
expect_eq "progress appends failure count" "$(ui_run_progress)" '  Run  2/1 · 1 failed'

# --- yt_bar capitalizes yt-dlp's lowercase log tags --------------------------
expect_eq "yt_bar capitalizes download tag" \
    "$(printf '[download] Downloading item 3 of 30\n' | yt_bar)" \
    '[Download] Downloading item 3 of 30'
expect_eq "yt_bar capitalizes extractor tag" \
    "$(printf '[generic] JCaQ4iFwwlzFD: Downloading webpage\n' | yt_bar)" \
    '[Generic] JCaQ4iFwwlzFD: Downloading webpage'
expect_eq "yt_bar keeps capitalized tags" \
    "$(printf '[Metadata] Adding metadata to file\n' | yt_bar)" \
    '[Metadata] Adding metadata to file'
expect_eq "yt_bar capitalizes every line" \
    "$(printf '[download] x\n[info] y\n' | yt_bar)" \
    '[Download] x
[Info] y'

# --- gallery_bar renders gallery-dl progress as a vdl bar -------------------
gallery_render=$(
    {
        printf '[cookies][info] Loaded browser cookies\n'
        printf '\r@@VDL_START /tmp/album/a.jpg\n'
        printf '\r@@VDL_PROGRESS 42 4.2M 10M 2.1M '
        printf '\r@@VDL_SUCCESS /tmp/album/a.jpg\n'
    } | COLUMNS=80 gallery_bar | tr '\r' '\n'
)
if [[ $gallery_render == *'[cookies][info] Loaded browser cookies'* ]]; then ok; else bad "gallery_bar log line: $gallery_render"; fi
if [[ $gallery_render == *'• a.jpg'* ]]; then ok; else bad "gallery_bar start line: $gallery_render"; fi
if [[ $gallery_render == *'42% 4.2M/10M 2.1M/s'* ]]; then ok; else bad "gallery_bar progress line: $gallery_render"; fi
if [[ $gallery_render == *'✓  a.jpg'* ]]; then ok; else bad "gallery_bar success line: $gallery_render"; fi
if [[ $gallery_render == *'@@VDL_'* ]]; then bad "gallery_bar leaked internal markers"; else ok; fi

gallery_throttled=$(
    {
        printf '\r@@VDL_PROGRESS 1 1K 100K 1K '
        printf '\r@@VDL_PROGRESS 2 2K 100K 1K '
        printf '\r@@VDL_PROGRESS 3 3K 100K 1K '
    } | COLUMNS=80 gallery_bar | tr '\r' '\n' | grep -c '%'
)
expect_eq "gallery_bar throttles same-second redraws" "$gallery_throttled" 1

gallery_log_tail=$(
    printf '\r@@VDL_PROGRESS 42 4.2M 10M 2.1M WARNING: retrying\n' \
        | COLUMNS=80 gallery_bar | tr '\r' '\n'
)
if [[ $gallery_log_tail == *'WARNING: retrying'* ]]; then ok; else bad "gallery_bar swallowed progress log: $gallery_log_tail"; fi

gallery_full=$(printf '\r@@VDL_PROGRESS 100 10M 10M 1M ' | COLUMNS=80 gallery_bar)
if [[ $gallery_full == *'[########################################] 100% 10M/10M 1M/s'* ]]; then
    ok
else
    bad "gallery_bar full bar: $gallery_full"
fi

gallery_unknown=$(printf '\r@@VDL_PROGRESS_BYTES 1.2M 300K ' | COLUMNS=80 gallery_bar)
if [[ $gallery_unknown == *'[----------------------------------------] 1.2M 300K/s'* ]]; then
    ok
else
    bad "gallery_bar unknown-size bar: $gallery_unknown"
fi

# --- impersonation target resolution -----------------------------------------
imp_list='Chrome-133    Macos-15  curl_cffi
Chrome-136    Macos-15  curl_cffi
Chrome-150    Macos-26  curl_cffi
Chrome-152    Windows-10 curl_cffi
Safari-17.2   Ios-17.2  curl_cffi'
expect_eq "imp: newest native chrome" "$(imp_resolve_target "$imp_list" chrome)" 'Chrome-136'
expect_eq "imp: safari family"        "$(imp_resolve_target "$imp_list" safari)" 'Safari-17.2'
expect_eq "imp: exact version"        "$(imp_resolve_target "$imp_list" chrome-133)" 'Chrome-133'
expect_eq "imp: exact newer version"  "$(imp_resolve_target "$imp_list" chrome-150)" 'Chrome-150'
expect_fail_fn "imp: unknown family"  imp_resolve_target "$imp_list" firefox
expect_fail_fn "imp: unavailable rows" \
    imp_resolve_target 'Chrome      -    curl_cffi (unavailable)' chrome
expect_eq "imp: bare target" \
    "$(imp_resolve_target 'Chrome      -    curl_cffi' chrome)" 'Chrome'
expect_fail_fn "imp: empty list"      imp_resolve_target '' chrome

# --- browser UA helpers ------------------------------------------------------
expect_eq "headless UA becomes chrome" \
    "$(chrome_ua_from_headless 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) HeadlessChrome/152.0.0.0 Safari/537.36')" \
    'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36'
expect_fail_fn "headless UA rejects garbage" chrome_ua_from_headless 'not a ua'
expect_eq "firefox ua from version" \
    "$(firefox_ua_for_version 'Mozilla Firefox 133.0')" \
    'Mozilla/5.0 (X11; Linux x86_64; rv:133.0) Gecko/20100101 Firefox/133.0'
expect_fail_fn "firefox ua rejects garbage" firefox_ua_for_version 'not a browser'

# --- UA cache path -----------------------------------------------------------
expect_eq "ua cache path honors XDG_CACHE_HOME" \
    "$(XDG_CACHE_HOME=/x vdl_ua_cache_path vivaldi 'Vivaldi 8.2.4133.96 stable')" \
    '/x/vdl/ua-vivaldi-Vivaldi-8-2-4133-96-stable'
expect_eq "ua cache path falls back to HOME" \
    "$(vdl_ua_cache_path brave 'Brave Browser 1.2.3')" \
    "$HOME/.cache/vdl/ua-brave-Brave-Browser-1-2-3"
expect_fail_fn "ua cache path needs a version" vdl_ua_cache_path vivaldi ''

# --- zip archive name validation ---------------------------------------------
if validate_zip_name 'run.zip'; then ok; else bad "validate_zip_name plain"; fi
if validate_zip_name 'my-batch'; then ok; else bad "validate_zip_name no ext"; fi
if validate_zip_name 'a.b.zip'; then ok; else bad "validate_zip_name dot"; fi
expect_fail_fn "zip rejects empty"      validate_zip_name ''
expect_fail_fn "zip rejects parent"     validate_zip_name '../victim.zip'
expect_fail_fn "zip rejects slash"      validate_zip_name 'sub/run.zip'
expect_fail_fn "zip rejects backslash"  validate_zip_name 'sub\run.zip'
expect_fail_fn "zip rejects dotdot"     validate_zip_name '..'
expect_fail_fn "zip rejects single dot" validate_zip_name '.'
expect_fail_fn "zip rejects embedded .." validate_zip_name 'a..b.zip'
expect_fail_fn "zip rejects option"     validate_zip_name '-r'

# --- --name validation and run-name collision resolution ---------------------
if validate_name 'movie.mp4'; then ok; else bad "validate_name plain"; fi
if validate_name 'episode 1'; then ok; else bad "validate_name space"; fi
if validate_name 'a..b.mkv'; then ok; else bad "validate_name embedded dots"; fi
expect_fail_fn "name rejects empty"      validate_name ''
expect_fail_fn "name rejects parent"     validate_name '../out.iso'
expect_fail_fn "name rejects absolute"   validate_name '/tmp/out.iso'
expect_fail_fn "name rejects slash"      validate_name 'sub/out.iso'
expect_fail_fn "name rejects backslash"  validate_name 'sub\out.iso'
expect_fail_fn "name rejects dotdot"     validate_name '..'
expect_fail_fn "name rejects single dot" validate_name '.'
expect_fail_fn "name rejects option"     validate_name '-x'

_claimed_names=()
claim_run_name 'same.iso'; expect_eq "claim first" "$_claimed_name" 'same.iso'
claim_run_name 'same.iso'; expect_eq "claim duplicate" "$_claimed_name" 'same.1.iso'
claim_run_name 'same.iso'; expect_eq "claim third" "$_claimed_name" 'same.2.iso'
claim_run_name 'archive.tar.gz'; expect_eq "claim tar.gz first" "$_claimed_name" 'archive.tar.gz'
claim_run_name 'archive.tar.gz'; expect_eq "claim tar.gz duplicate" "$_claimed_name" 'archive.tar.1.gz'
_claimed_names=()
free_dir=$(mktemp -d)
: > "$free_dir/a.iso"
claim_free_name "$free_dir" 'a.iso'; expect_eq "claim free on disk" "$_claimed_name" 'a.1.iso'
claim_free_name "$free_dir" 'a.iso'; expect_eq "claim free in map" "$_claimed_name" 'a.2.iso'
rm -rf "$free_dir"
_claimed_names=()

# --- JSON escaping -----------------------------------------------------------
expect_eq "json quote/backslash" "$(json_escape 'a"b\c')" 'a\"b\\c'
expect_eq "json newline/tab" "$(json_escape $'a\nb\tc')" 'a\nb\tc'
expect_eq "json control char" "$(json_escape $'a\001b')" 'a\u0001b'
expect_eq "json plain utf8" "$(json_escape 'héllo')" 'héllo'

# --- download_images without yt-dlp preserves partial and sets failure -------
# shellcheck source=lib/vdl/images.sh
source "$root/lib/vdl/images.sh"
utmp=$(mktemp -d)
mkdir -p "$utmp/bin" "$utmp/dl"
cat > "$utmp/bin/aria2c" <<'EOF'
#!/usr/bin/env bash
dir='' prev=''
for a in "$@"; do
    [[ $prev == -d ]] && dir=$a
    prev=$a
done
printf 'trunc' > "$dir/p.jpg"
: > "$dir/p.jpg.aria2"
exit 1
EOF
chmod +x "$utmp/bin/aria2c"
# shellcheck disable=SC2034,SC2329  # globals and have() override are consumed by download_images
if (
    PATH="$utmp/bin:$PATH"
    have() { [[ $1 != yt-dlp ]] && command -v "$1" >/dev/null 2>&1; }
    quiet=1 no_aria=0 rc=0 img_ok=0 img_fail=0 img_skip=0 ua='' aria_hook='' run_manifest=''
    save_dir=$utmp/dl tmp_dir=$utmp
    img_urls=('https://example.com/p.jpg')
    img_refs=('https://example.com/album')
    img_dirs=("$utmp/dl")
    failed_items=() yt_common=() passthru=()
    download_images >/dev/null 2>&1
    (( rc != 0 && img_fail == 1 && img_ok == 0 )) \
        && [[ -f $utmp/dl/p.jpg && -f $utmp/dl/p.jpg.aria2 ]]
); then
    ok
else
    bad "download_images without yt-dlp must keep partial+.aria2 and record failure"
fi
rm -rf "$utmp"

# --- expand_tilde and inline config comments --------------------------------
expect_eq "expand_tilde bare"    "$(expand_tilde '~')"       "$HOME"
# shellcheck disable=SC2088  # passing literal ~/ path to expand_tilde
expect_eq "expand_tilde subpath" "$(expand_tilde '~/sub/a')"  "$HOME/sub/a"
expect_eq "expand_tilde abs"     "$(expand_tilde '/tmp/a')"   '/tmp/a'
expect_eq "expand_tilde other"   "$(expand_tilde '~nobody')"  '~nobody'

cfg_utmp=$(mktemp -d)
printf 'GALLERY=1        # inline comment\nIMAGES=yes # second comment\n' > "$cfg_utmp/config"
if (
    export VDL_CONFIG_DIR=$cfg_utmp
    unset VDL_GALLERY VDL_IMAGES
    read_vdl_config
    [[ ${VDL_GALLERY:-} == 1 && ${VDL_IMAGES:-} == yes ]]
); then
    ok
else
    bad "read_vdl_config should strip inline comments"
fi
rm -rf "$cfg_utmp"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 )) || exit 1
