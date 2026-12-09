# shellcheck shell=bash
# shellcheck disable=SC2154

# Regression tests for audit fixes: yt-dlp --downloader syntax, duplicate/rename
# collision handling with aria2c, overwrite failure accounting, image proxy/scheme,
# --output path edge cases, % escaping, inline config comments, and banner state.

# --- yt-dlp uses valid http:aria2c / http:native syntax ---------------------
run -n --no-impersonate 'https://example.com/watch?v=abc'
if arg_is 'http:aria2c' && ! arg_has 'http,https:'; then
    ok
else
    bad "media yt-dlp should pass http:aria2c instead of invalid http,https:aria2c"
fi

run -n --no-aria --no-impersonate 'https://example.com/file.iso'
if arg_is 'http:native' && ! arg_has 'http,https:'; then
    ok
else
    bad "direct yt-dlp should pass http:native instead of invalid http,https:native"
fi

# --- duplicate direct basename when first file exists uses -o file.1.iso ----
dup_skip=$tmp/audit_dup_skip
mkdir -p "$dup_skip"
printf 'old-first\n' > "$dup_skip/file.iso"
export FAKE_ARIA_DUP=yes
run -n --download-dir "$dup_skip" \
    'https://example.com/a/file.iso' 'https://example.com/b/file.iso'
rc=$?
unset FAKE_ARIA_DUP
if [[ $rc -eq 0 ]] \
    && [[ $(cat "$dup_skip/file.iso") == 'old-first' ]] \
    && [[ -f $dup_skip/file.1.iso ]] \
    && arg_is '-o' && arg_is 'file.1.iso'; then
    ok
else
    bad "duplicate direct basename after skip must pass -o file.1.iso to aria2c"
fi

# --- overwrite failure with pre-existing destination is not reported skipped -
ow_fail=$tmp/audit_ow_fail
mkdir -p "$ow_fail"
printf 'old-file\n' > "$ow_fail/file.iso"
export FAKE_ARIA_FAIL=yes FAKE_YTDLP_FAIL=forbidden
run -n --no-impersonate --on-collision overwrite --download-dir "$ow_fail" \
    'https://example.com/file.iso'
rc=$?
unset FAKE_ARIA_FAIL FAKE_YTDLP_FAIL
if [[ $rc -ne 0 ]] \
    && grep -q 'Direct.*: 0 OK, 1 Failed' "$out" \
    && ! grep -q 'Skipped' "$out"; then
    ok
else
    bad "failed aria2c under overwrite must fail rather than report skipped"
fi

# --- --images --on-collision rename passes -o to aria2c ---------------------
img_ren=$tmp/audit_img_ren
mkdir -p "$img_ren/Test Album"
printf 'old-pic1\n' > "$img_ren/Test Album/pic1.jpg"
export FAKE_GENERIC_PAGE=yes FAKE_ARIA_DUP=yes
run -n --no-impersonate --images --on-collision rename \
    --download-dir "$img_ren" 'https://example.com/watch?v=abc'
rc=$?
unset FAKE_GENERIC_PAGE FAKE_ARIA_DUP
if [[ $rc -eq 0 ]] \
    && [[ $(cat "$img_ren/Test Album/pic1.jpg") == 'old-pic1' ]] \
    && [[ -f "$img_ren/Test Album/pic1.1.jpg" ]] \
    && arg_is '-o' && arg_is 'pic1.1.jpg'; then
    ok
else
    bad "--images --on-collision rename must pass -o and keep existing pic1.jpg"
fi

# --- --images forwards --proxy to aria2c and yt-dlp fallback ----------------
export FAKE_GENERIC_PAGE=yes FAKE_ARIA_FAIL=yes
run -n --no-impersonate --images --proxy 'http://127.0.0.1:8888' \
    'https://example.com/watch?v=abc'
unset FAKE_GENERIC_PAGE FAKE_ARIA_FAIL
if arg_is '--all-proxy=http://127.0.0.1:8888' && arg_is '--proxy' && arg_is 'http://127.0.0.1:8888'; then
    ok
else
    bad "--images must forward --proxy to aria2c and yt-dlp fallback"
fi

# --- --output trailing slash with dot, dotfile, and quoted ~ ----------------
run --dry-run --json --output '/tmp/v1.0/' 'https://example.com/a.iso'
if python3 - "$out" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["save_dir"] == "/tmp/v1.0", d
PY
then
    ok
else
    bad "--output /tmp/v1.0/ should be treated as a directory"
fi

run --dry-run --json --output '/tmp/.hidden' 'https://example.com/a.iso'
if python3 - "$out" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["save_dir"] == "/tmp/.hidden", d
PY
then
    ok
else
    bad "--output /tmp/.hidden should be treated as a directory"
fi

# shellcheck disable=SC2088  # testing literal quoted ~/ expansion in vdl
run --dry-run --json --output '~/sub/a.iso' 'https://example.com/a.iso'
if python3 - "$out" "$home" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["save_dir"] == sys.argv[2] + "/sub", d
PY
then
    ok
else
    bad "--output ~/sub/a.iso should expand ~"
fi

run --dry-run --json --download-dir '~' 'https://example.com/a.iso'
if python3 - "$out" "$home" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["save_dir"] == sys.argv[2], d
PY
then
    ok
else
    bad "--download-dir ~ should expand bare ~"
fi

# --- --name escapes % for yt-dlp media templates ----------------------------
run -n --no-impersonate --name '100%' 'https://example.com/watch?v=abc'
last_o=$(awk '/^ARG -o$/{getline; val=$0} END{print val}' "$log")
if [[ $last_o == 'ARG 100%%.%(ext)s' ]]; then
    ok
else
    bad "--name with % should escape literal % to %% for yt-dlp (got $last_o)"
fi

# --- config file inline comments work ---------------------------------------
icfg=$tmp/audit_inline_cfg
mkdir -p "$icfg"
printf 'GALLERY=1        # same as --gallery\n' > "$icfg/config"
VDL_CONFIG_DIR=$icfg run --dry-run --json 'https://example.com/watch?v=abc'
if python3 - "$out" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["counts"]["gallery"] == 1 and d["counts"]["media"] == 0, d
PY
then
    ok
else
    bad "config inline comments should be stripped before setting VDL_GALLERY"
fi
