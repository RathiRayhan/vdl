#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154,SC2329  # globals live in bin/vdl; functions invoked from there
#
# vdl helpers: usage, value parsing/normalization, browser detection,
# clipboard, config file, and the URL classification rule.  Sourced by
# bin/vdl; every function here is pure (no side effects on vdl state).

usage() {
    cat <<'EOF'
vdl - versatile downloader for Linux (yt-dlp + aria2c + gallery-dl)

Usage:
  vdl [options] <url> | <links.txt>
  vdl [options]                    # no URL: takes the link from the clipboard

Options:
  -b, --browser NAME       Browser to take cookies from (default: auto-detect)
                           vivaldi firefox brave chromium chrome edge opera
                           safari whale none    (NAME:PROFILE also works)
  -n, --no-cookies         Do not read browser cookies
  -q, --quality HEIGHT     Max video height (default: 1080; 2k=1440, 4k=2160)
  -a, --audio              Audio only, converted to MP3 320k
  -i, --batch-file FILE    Read URLs from FILE (repeatable)
      --no-aria            Do not use aria2c (direct files go to yt-dlp too)
      --no-impersonate     Disable browser TLS impersonation
      --download-dir DIR   Save under DIR (bare names go in the vdl folder)
      --dry-run            Show what would be done, then exit
      --dedupe             Remove duplicate files downloaded in this run
      --images             Also download images embedded in album pages
      --gallery            Use gallery-dl for gallery/file hosts, and for
                           every non-direct URL when given explicitly
      --quiet              Suppress banner, status and progress output
      --aria-opts OPTS     Extra options for aria2c
      --max-speed RATE     Overall download speed limit (e.g. 1M, 500K)
      --limit-speed RATE   Per-download speed limit
      --name NAME          Save a single download under this plain filename
                           (no path separators or ..)
      --output PATH        Exact destination: file path (with extension) or
                           folder for a single URL
      --zip[=NAME.zip]     Archive this run's downloads into a zip; refuses
                           a name that collides with a downloaded file
      --on-collision MODE  Existing destination policy for direct files and
                           embedded images: skip (default), rename, fail,
                           overwrite.  Media/gallery keep engine naming.
      --referer URL        Send this Referer header
      --user-agent UA      Send this User-Agent header
      --proxy URL          Route downloads through this proxy
      --json               Print a machine-readable run report to stdout
      --json-lines         Print one JSON object per item, then a summary
      --doctor             Check installed tools, config, browser, and paths
  -h, --help               Show this help
  -V, --version            Show version

Any other option is passed straight through to yt-dlp. Flags that take a
value can always be written as --flag=value; that form is never mistaken
for a URL or a batch file.

Environment:
  VDL_SAVE_DIR        Download directory (default: XDG download dir + /vdl)
  VDL_BROWSER         Default browser, overridden by -b
  VDL_QUALITY         Default max height, overridden by -q
  VDL_TMP_KEEP_DAYS   Days to keep interrupted temp run directories in cache
  VDL_IMPERSONATE     auto | off | <target> (default: auto = chrome)
  VDL_IMAGES          1 | yes to always scan album pages for images
  VDL_GALLERY         1 | yes to enable --gallery mode by default
  VDL_CONFIG          Extra yt-dlp config file
                      (default: ~/.config/vdl/yt-dlp.conf)
  VDL_CONFIG_DIR      Directory for vdl's own config file
                      (default: ~/.config/vdl)
  NO_COLOR            Disable colored output

A vdl-specific config file ($VDL_CONFIG_DIR/config) provides KEY=VALUE
defaults mirroring the VDL_* variables.  Command-line flags and exported
environment variables take precedence over both.

Examples:
  vdl                                     # URL from clipboard
  vdl links.txt                           # every URL listed in links.txt
  vdl -q 720 links.txt
  vdl -a "https://example.com/album"
  vdl -n "https://example.com/file.iso"
  vdl --no-aria -F "https://example.com/video"
  vdl --dry-run "https://example.com/file.iso"
  vdl --download-dir ~/tmp "https://example.com/file.zip"
  vdl --name my-archive "https://example.com/file.zip"
  vdl --output ~/Videos/movie.mp4 "https://example.com/video"
  vdl --zip=my-batch.zip url1 url2 url3
  vdl --images "https://example.com/album/abc123"
  vdl --gallery "https://example.com/gallery/abc123"
  vdl magnet:?xt=urn:btih:abc123
EOF
}

need_value() {
    err "Option $1 requires a value"
    exit 2
}

detect_browser() {
    local name dir
    while IFS='|' read -r name dir; do
        if [[ -d $dir ]]; then
            printf '%s\n' "$name"
            return 0
        fi
    done <<EOF
vivaldi|$HOME/.config/vivaldi
firefox|$HOME/.mozilla/firefox
brave|$HOME/.config/BraveSoftware/Brave-Browser
chromium|$HOME/.config/chromium
chrome|$HOME/.config/google-chrome
edge|$HOME/.config/microsoft-edge
opera|$HOME/.config/opera
EOF
    printf 'none\n'
}

# Map a resolved browser name to its executable candidates (first hit wins).
browser_binary() {
    case $1 in
        vivaldi)  printf 'vivaldi\n' ;;
        firefox)  printf 'firefox\n' ;;
        brave)    printf 'brave-browser\nbrave\n' ;;
        chromium) printf 'chromium\nchromium-browser\n' ;;
        chrome)   printf 'google-chrome\ngoogle-chrome-stable\n' ;;
        edge)     printf 'microsoft-edge\n' ;;
        opera)    printf 'opera\n' ;;
        *) return 1 ;;
    esac
}

# Headless mode brands the UA with HeadlessChrome; the real window (the one
# that solved Cloudflare's challenge) sends the plain Chrome token.
chrome_ua_from_headless() {
    local ua=${1:-}
    [[ $ua == Mozilla/* ]] || return 1
    printf '%s\n' "${ua/HeadlessChrome/Chrome}"
}

# A Firefox User-Agent built from "Mozilla Firefox N.N" version output.
firefox_ua_for_version() {
    local ver=${1:-}
    ver=${ver##* }
    [[ $ver =~ ^[0-9]+\.[0-9]+ ]] || return 1
    printf 'Mozilla/5.0 (X11; Linux x86_64; rv:%s) Gecko/20100101 Firefox/%s\n' "$ver" "$ver"
}

# Probe a Chromium-family binary for the User-Agent it really sends.  A
# headless instance in a throwaway profile answers its DevTools /json/version
# endpoint, whose User-Agent field matches the real browser apart from the
# HeadlessChrome token, which is rewritten back to Chrome.  Prints the UA or
# nothing.
chromium_ua() {
    local bin=${1:-} profile port pid ua i
    [[ -n $bin ]] || return 1
    have curl || return 1
    profile=$(mktemp -d) || return 1
    port=$(( 20000 + RANDOM % 20000 ))
    setsid "$bin" --headless=new --disable-gpu --no-first-run \
        --no-default-browser-check --user-data-dir="$profile" \
        --remote-debugging-port=$port about:blank >/dev/null 2>&1 &
    pid=$!
    ua=''
    for (( i = 0; i < 40; i++ )); do
        ua=$(curl -s --max-time 1 "http://127.0.0.1:$port/json/version" 2>/dev/null \
            | sed -n 's/.*"User-Agent"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p') || ua=''
        [[ -n $ua ]] && break
        sleep 0.25
    done
    kill -- -"$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    rm -rf -- "$profile"
    chrome_ua_from_headless "$ua"
}

# The cache file for a probed browser User-Agent.  Keyed by browser name and
# its --version line, so the headless probe reruns only after an update.
vdl_ua_cache_path() {
    local name=${1:-} ver=${2:-} dir
    [[ -n $name && -n $ver ]] || return 1
    dir=${XDG_CACHE_HOME:-$HOME/.cache}/vdl
    printf '%s/ua-%s-%s\n' "$dir" "$name" \
        "$(printf '%s' "$ver" | tr -c '[:alnum:]' '-' | tr -s '-')"
}

# When cookies come from a real browser, mirror that browser's User-Agent.
# Cloudflare's clearance cookie is bound to the UA that solved the challenge,
# so a mismatched UA would make the cookies useless.  Chromium-family UAs
# need a headless probe, so its result is cached per browser version and the
# probe reruns only after the browser updates.
match_browser_ua() {
    [[ -n $ua ]] && return 0
    [[ $browser == none ]] && return 0
    local name=${browser%%:*} bin ver cache_file cache_dir
    name=${name,,}
    while IFS= read -r bin; do
        have "$bin" || continue
        ver=$(timeout 8 "$bin" --version 2>/dev/null) || ver=''
        case $name in
            firefox)
                # Derived from the version alone; no probe to cache.
                ua=$(firefox_ua_for_version "$ver")
                [[ -n $ua ]] && break
                ;;
            *)
                if [[ -n $ver ]]; then
                    cache_file=$(vdl_ua_cache_path "$name" "$ver") || cache_file=''
                    if [[ -n $cache_file && -f $cache_file ]]; then
                        ua=$(<"$cache_file")
                        [[ $ua == Mozilla/* ]] || ua=''
                    fi
                fi
                if [[ -z $ua ]]; then
                    note "Probing $name for its User-Agent…"
                    ua=$(chromium_ua "$bin")
                    if [[ -n $ua && -n $cache_file ]]; then
                        cache_dir=$(dirname -- "$cache_file")
                        mkdir -p "$cache_dir" 2>/dev/null
                        rm -f "$cache_dir"/ua-"$name"-*
                        printf '%s\n' "$ua" > "$cache_file" 2>/dev/null || true
                    fi
                fi
                [[ -n $ua ]] && break
                ;;
        esac
    done < <(browser_binary "$name")
}

read_clipboard() {
    local out=''

    if [[ -n ${WAYLAND_DISPLAY:-} ]] && have wl-paste; then
        out=$(wl-paste -n 2>/dev/null) || out=''
    elif [[ -n ${DISPLAY:-} ]] && have xclip; then
        out=$(xclip -o -selection clipboard 2>/dev/null) || out=''
    elif [[ -n ${DISPLAY:-} ]] && have xsel; then
        out=$(xsel --clipboard --output 2>/dev/null) || out=''
    elif have wl-paste; then
        out=$(wl-paste -n 2>/dev/null) || out=''
    fi

    [[ -n $out ]] || return 1
    printf '%s\n' "$out"
}

normalize_quality() {
    local q=${1,,}
    q=${q%p}
    case $q in
        2k)   q=1440 ;;
        4k)   q=2160 ;;
        8k)   q=4320 ;;
    esac
    [[ $q =~ ^[1-9][0-9]*$ ]] || return 1
    printf '%s\n' "$q"
}

# yt-dlp's own capability list is authoritative: curl_cffi may be importable
# and still unusable for individual targets (a too-old curl_cffi).  Target
# names sit in the first column, either bare ("Chrome") or versioned
# ("Chrome-133"), with the OS in the second.  A bare request matches the
# family's versioned rows, but only those sharing the OS of the family's
# first row — those are the targets the installed curl_cffi natively ships;
# later rows can need a newer curl_cffi than the one installed.  The highest
# version among them wins.  An explicit versioned request picks exactly
# that target.
imp_resolve_target() {
    local list=${1:-} want=${2:-}
    [[ -n $list && -n $want ]] || return 1
    printf '%s\n' "$list" | awk -v w="$want" '
        function considered(name) {
            wl = tolower(w)
            if (name == wl) return 1
            return name ~ ("^" wl "-")
        }
        considered(tolower($1)) && $0 !~ /\(unavailable\)/ {
            if (!seen) { os0 = $2; seen = 1 }
            if ($2 != os0) next
            v = $1
            sub(/^[^-]*-/, "", v)
            if (v + 0 >= best) { best = v + 0; name = $1 }
        }
        END { if (name != "") print name; else exit 1 }
    '
}

# Convert a speed string like "1M", "500K", "1.5M" or "1G" to bytes/second.
# A plain integer works with both aria2c and yt-dlp and avoids their different
# handling of units and decimals.
normalize_speed() {
    local s=${1// /}
    local lower=${s,,}
    local num frac unit scale=1 denom=1 frac_val=0
    local int_val i

    # Accept digits, an optional fractional part, and an optional K/M/G unit.
    [[ $lower =~ ^([0-9]+)(\.([0-9]{1,6}))?([kmg])?$ ]] || return 1

    num=${BASH_REMATCH[1]}
    frac=${BASH_REMATCH[3]}
    unit=${BASH_REMATCH[4]}

    # A fractional byte count is meaningless; require a unit for decimals.
    if [[ -z $unit && -n $frac ]]; then
        return 1
    fi

    case $unit in
        k) scale=1024 ;;
        m) scale=$((1024 * 1024)) ;;
        g) scale=$((1024 * 1024 * 1024)) ;;
    esac

    int_val=$((10#$num))
    if [[ -n $frac ]]; then
        frac_val=$((10#$frac))
        for ((i = 0; i < ${#frac}; i++)); do
            denom=$((denom * 10))
        done
    fi

    printf '%s\n' "$((int_val * scale + frac_val * scale / denom))"
}

# Return the URL basename used for direct-file naming, or fail when the URL
# has no usable basename (the caller then falls back to a yt-dlp template).
url_filename() {
    local url=${1-} raw='' name='' out='' byte ch hex i
    # Honour a ?filename= / ?file= query parameter (file hosts name the
    # download there, not in the path).  Only a *valid* %HH pair is decoded: a
    # literal % stays literal, and a backslash in the value is never treated
    # as an escape (printf %b would turn \n into a newline and \c would
    # truncate the name).
    if [[ $url == *[\?\&]filename=* ]]; then
        raw=${url#*[\?\&]filename=}
        raw=${raw%%\&*}
        raw=${raw%%\#*}
    elif [[ $url == *[\?\&]file=* ]]; then
        raw=${url#*[\?\&]file=}
        raw=${raw%%\&*}
        raw=${raw%%\#*}
    fi
    if [[ -n $raw ]]; then
        for ((i = 0; i < ${#raw}; i++)); do
            ch=${raw:i:1}
            if [[ $ch == % ]]; then
                hex=${raw:i+1:2}
                if [[ $hex =~ ^[0-9A-Fa-f]{2}$ ]]; then
                    printf -v byte '%b' "\\x$hex"
                    out+=$byte
                    i=$((i + 2))
                    continue
                fi
            fi
            out+=$ch
        done
        name=$out
        name=${name#\"}
        name=${name%\"}
        name=${name#\'}
        name=${name%\'}
    else
        name=${url%%\?*}
        name=${name%%#*}
    fi
    # Strip any directory component from either separator so a decoded or
    # raw value can never escape the save directory.
    name=${name##*/}
    name=${name##*\\}
    [[ -n $name ]] || return 1
    case $name in
        .|..) return 1 ;;
    esac
    # A control character (embedded newline, NUL, ...) would corrupt the
    # line-oriented run manifest, so reject the name entirely.
    [[ $name == *[$'\x01'-$'\x1f'$'\x7f']* ]] && return 1
    printf '%s\n' "$name"
}

# Sanitize an album/page title the same way yt-dlp does for its playlist
# folders (invalid characters become their full-width lookalikes), so
# embedded images land in the same folder as the page's videos.
sanitize_title() {
    local t=$1
    t=${t//\//⧸}
    t=${t//\\/⧹}
    t=${t//:/：}
    t=${t//\?/？}
    t=${t//\*/＊}
    t=${t//\"/＂}
    t=${t//</＜}
    t=${t//>/＞}
    t=${t//|/丨}
    while [[ $t == *[[:space:].] ]]; do
        t=${t%[[:space:].]}
    done
    printf '%s\n' "$t"
}

# Build common network/auth arguments for yt-dlp invocations (downloads and probes).
# Populates _yt_net_args without subshells.
declare -a _yt_net_args=()
build_yt_net_args() {
    _yt_net_args=()
    [[ ${browser:-none} != none ]] && _yt_net_args+=( --cookies-from-browser "$browser" )
    [[ -n ${impersonate:-} ]]      && _yt_net_args+=( --impersonate "$impersonate" )
    [[ -n ${ua:-} ]]               && _yt_net_args+=( --user-agent "$ua" )
    [[ -n ${referer:-} ]]          && _yt_net_args+=( --referer "$referer" )
    [[ -n ${proxy:-} ]]            && _yt_net_args+=( --proxy "$proxy" )
}

# Expand a leading ~ or ~/ using $HOME without touching ~ inside paths.
# shellcheck disable=SC2088  # literal tilde prefix is intentional
expand_tilde() {
    local p=$1
    if [[ $p == '~' ]]; then
        printf '%s\n' "$HOME"
    elif [[ $p == '~/'* ]]; then
        printf '%s\n' "$HOME/${p:2}"
    else
        printf '%s\n' "$p"
    fi
}

# Read the vdl-specific config file ($XDG_CONFIG_HOME/vdl/config or
# ~/.config/vdl/config).  It is a simple KEY=VALUE file; lines starting with #
# are comments.  Environment variables and CLI flags take precedence, so this
# function only sets defaults that haven't already been provided.
read_vdl_config() {
    local conf="${VDL_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/vdl}/config"
    [[ -f $conf ]] || return 0

    local key val
    while IFS='=' read -r key val || [[ -n $key ]]; do
        # strip CR and surrounding whitespace
        key=${key%$'\r'}
        key=${key#"${key%%[![:space:]]*}"}
        key=${key%"${key##*[![:space:]]}"}
        val=${val%$'\r'}
        val=${val%%[[:space:]]#*}
        val=${val#"${val%%[![:space:]]*}"}
        val=${val%"${val##*[![:space:]]}"}
        # skip comments and blank lines
        [[ -z $key || $key == \#* ]] && continue

        case $key in
            BROWSER)      [[ -z ${VDL_BROWSER:-} ]] && export VDL_BROWSER=$val ;;
            QUALITY)      [[ -z ${VDL_QUALITY:-} ]] && export VDL_QUALITY=$val ;;
            SAVE_DIR)     [[ -z ${VDL_SAVE_DIR:-} ]] && export VDL_SAVE_DIR=$val ;;
            IMPERSONATE)  [[ -z ${VDL_IMPERSONATE:-} ]] && export VDL_IMPERSONATE=$val ;;
            IMAGES)       [[ -z ${VDL_IMAGES:-} ]] && export VDL_IMAGES=$val ;;
            GALLERY)      [[ -z ${VDL_GALLERY:-} ]] && export VDL_GALLERY=$val ;;
            TMP_KEEP_DAYS) [[ -z ${VDL_TMP_KEEP_DAYS:-} ]] && export VDL_TMP_KEEP_DAYS=$val ;;
            CONFIG)       [[ -z ${VDL_CONFIG:-} ]] && export VDL_CONFIG=$val ;;
        esac
    done < "$conf"
}

# Reject archive names that could escape save_dir or look like options.
validate_zip_name() {
    local name=$1
    [[ -n $name ]] || return 1
    case $name in
        */*|*\\*|*..*|.) return 1 ;;
        -*) return 1 ;;
    esac
    return 0
}

# Reject --name values that could escape save_dir or look like options.
# Unlike validate_zip_name, a literal ".." inside a filename is allowed:
# without a path separator it cannot traverse.
validate_name() {
    local name=$1
    [[ -n $name ]] || return 1
    case $name in
        */*|*\\*|.|..|-*) return 1 ;;
    esac
    return 0
}

declare -A _claimed_names=()
_claimed_name=''

# Claim a filename for one run, appending .1, .2, ... before the extension
# when an earlier URL already claimed the same basename.  The result is stored
# in _claimed_name; callers must not use command substitution because that
# would update the map in a subshell.  The caller resets the map per directory.
claim_run_name() {
    local name=$1 stem ext n
    if [[ -z ${_claimed_names[$name]:-} ]]; then
        _claimed_names[$name]=1
        _claimed_name=$name
        return 0
    fi
    if [[ $name == *.* && ${name%.*} != '' ]]; then
        stem=${name%.*}
        ext=.${name##*.}
    else
        stem=$name
        ext=''
    fi
    n=1
    while [[ -n ${_claimed_names[$stem.$n$ext]:-} ]]; do
        n=$((n + 1))
    done
    name=$stem.$n$ext
    _claimed_names[$name]=1
    _claimed_name=$name
}

# Claim a name that is free both in DIR and in this run's claim map.
claim_free_name() {
    local dir=$1 name=$2 stem ext n cand
    if [[ -z ${_claimed_names[$name]:-} && ! -e $dir/$name ]]; then
        _claimed_names[$name]=1
        _claimed_name=$name
        return 0
    fi
    if [[ $name == *.* && ${name%.*} != '' ]]; then
        stem=${name%.*}
        ext=.${name##*.}
    else
        stem=$name
        ext=''
    fi
    n=1
    while :; do
        cand=$stem.$n$ext
        if [[ -z ${_claimed_names[$cand]:-} && ! -e $dir/$cand ]]; then
            _claimed_names[$cand]=1
            _claimed_name=$cand
            return 0
        fi
        n=$((n + 1))
    done
}

# The single routing rule: does this URL look like a direct file?  Magnet
# links and .torrent files always do; archive/image extensions do; plain
# video files do unless we are in audio mode.  Everything else is a page,
# playlist or stream handled by yt-dlp.
url_is_direct() {
    local url=$1 fname path
    path=${url,,}
    if fname=$(url_filename "$url" 2>/dev/null); then
        path=${fname,,}
    else
        path=${path%%\?*}
        path=${path%%#*}
    fi
    [[ $path == magnet:* ]] && return 0
    [[ $path =~ \.torrent$ ]] && return 0
    [[ $path =~ \.(zip|rar|7z|iso|exe|msi|dmg|pkg|deb|rpm|appimage|flatpak|tar|tgz|tbz2|tbz|txz|tlz|gz|xz|zst|bz2|pdf|epub|apk|bin|img|dat|test|jpe?g|png|webp|gif)$ ]] && return 0
    (( ! audio )) && [[ $path =~ \.(mp4|mkv|webm|avi|mov|flv)$ ]] && return 0
    return 1
}
