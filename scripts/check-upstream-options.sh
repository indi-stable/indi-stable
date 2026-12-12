#!/bin/bash
#
# Watch upstream indi-3rdparty's top-level build options against the drivers
# this project builds: REPORT what changed for a human to review, and FAIL
# only when the build could no longer be trusted to build what it says.
#
# THE SCOPE IS A BUILD LIST. core/rpm/indi-stable-3rdparty-drivers.spec and
# core/deb-3rdparty-drivers/rules each name the options they build, between
# "BEGIN drivers-on" / "END drivers-on" markers, and pass every OTHER
# option(WITH_...) upstream declares OFF. So a driver upstream adds is off
# until someone adds it, whatever its default, and an upstream change can no
# longer widen what we package. DESIGN.md, "Upstream build-system facts", has
# the history: this was a deny-list, under which WITH_SCOPELINK (v2.2.5)
# shipped unchosen and WITH_TYR/WITH_WEATHER_MQTT (v2.2.6) could only be held
# back by failing the whole release.
#
# WHAT IS REPORTED (exit 0; written to $REPORT_FILE when set, which CI turns
# into a GitHub issue) -- each relative to core/3rdparty-upstream-options.txt,
# the upstream surface as last REVIEWED:
#   - an option upstream now declares that the review has not seen     (NEW)
#   - a reviewed option upstream no longer declares                    (GONE)
#   - a reviewed option whose default changed                       (CHANGED)
# None of these changes what is built. Review means: add the driver (its name
# in BOTH lists, plus its package in the spec's %files and in
# core/deb-3rdparty-drivers/, verified on both distros like any other
# slice), or decline it -- then --regenerate to record the surface as
# reviewed. Regenerating without deciding just silences the report.
#
# WHAT FAILS (exit 1) -- each means the build is not doing what it says:
#   - the spec's and the Debian rules' lists differ
#   - a listed option is not declared upstream (withdrawn or renamed): the
#     build itself would also fail on it, later and less clearly
#   - the build's option-NAME grep finds a different set than the parser
#     below. The packagings read names with a single-line grep, which would
#     miss an option( split across lines and leave that option at upstream's
#     default -- the one way something unlisted could still build. Both
#     packagings must also contain that grep verbatim (NAME_PATTERN), so
#     this check is testing the expression they actually run.
#
# WHY THE PARSER STAYS, though the build no longer needs defaults: the report
# does (CHANGED, and the default shown for NEW), and the parser is what the
# grep is checked against. It walks to the MATCHING close paren because
# `option(WITH_LIBCAMERA "Install Libcamera Driver (Raspberry PI)" Off)` has a
# ')' inside its description, and a regex stopping at the first ')' loses the
# default. A control below plants exactly that shape.
#
# Read-only unless --regenerate is passed. Needs no root, builds nothing.
#
# Run as: bash scripts/check-upstream-options.sh <upstream-tag>
#         bash scripts/check-upstream-options.sh --file <CMakeLists.txt>
#         bash scripts/check-upstream-options.sh <upstream-tag> --regenerate
#   e.g.  bash scripts/check-upstream-options.sh v2.2.6
#         REPORT_FILE=/tmp/report.md bash scripts/check-upstream-options.sh v2.2.6
#
# Fetches ONLY the top-level CMakeLists.txt from the tag (a few kB), not the
# 300 MB source tarball -- every option the build list names is declared
# there, which the "listed option not declared" check would flag otherwise.
#
set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
SNAPSHOT="${SNAPSHOT:-$REPO_ROOT/core/3rdparty-upstream-options.txt}"
SPEC="${SPEC:-$REPO_ROOT/core/rpm/indi-stable-3rdparty-drivers.spec}"
RULES="${RULES:-$REPO_ROOT/core/deb-3rdparty-drivers/rules}"
REPORT_FILE="${REPORT_FILE:-}"
SKIP_CONTROLS="${SKIP_CONTROLS:-0}"

# The exact expression both packagings run to read option names. Checked for
# verbatim below; change it here and in both packagings together.
NAME_PATTERN='option[[:space:]]*\([[:space:]]*WITH_[A-Za-z0-9_-]+'

command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 is required" >&2; exit 1; }

REGEN=0
MODE=""
ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --regenerate) REGEN=1 ;;
    --file)       MODE=file; shift; ARG=${1:?--file needs a path} ;;
    -h|--help)    sed -n '2,55p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)           echo "ERROR: unknown flag $1" >&2; exit 1 ;;
    *)            MODE=tag; ARG="$1" ;;
  esac
  shift
done
[ -n "$MODE" ] || { echo "usage: check-upstream-options.sh <upstream-tag> | --file <CMakeLists.txt> [--regenerate]" >&2; exit 1; }

# ------------------------------------------------------------------ parser
# Quote-aware walk to the MATCHING close paren. See the header for why a
# regex to the first ')' is not good enough.
PARSE_PY=$(cat <<'PYEOF'
import re, sys

def parse(text):
    out = []
    for m in re.finditer(r'\boption\s*\(', text):
        i = m.end()
        depth, inq, tok, toks = 1, False, '', []
        while i < len(text) and depth:
            c = text[i]
            if inq:
                if c == '"':
                    inq = False
                    toks.append(tok); tok = ''
                else:
                    tok += c
            elif c == '"':
                inq = True
                if tok: toks.append(tok); tok = ''
            elif c == '(':
                depth += 1; tok += c
            elif c == ')':
                depth -= 1
                if depth == 0:
                    if tok.strip(): toks.append(tok.strip())
                else:
                    tok += c
            elif c.isspace():
                if tok.strip(): toks.append(tok.strip())
                tok = ''
            else:
                tok += c
            i += 1
        toks = [t for t in toks if t != '']
        if len(toks) < 2 or not toks[0].startswith('WITH_'):
            continue
        out.append((toks[0], toks[-1].strip().upper()))
    return out

src = open(sys.argv[1], encoding='utf-8', errors='replace').read()

# An option declared more than once with DIFFERENT defaults sits in mutually
# exclusive if/else branches keyed on a dependency found ON THE BUILD HOST
# (WITH_WEBCAM on FFmpeg, WITH_NUT on NUTClient, WITH_WEATHER_MQTT on
# libmosquitto). Recorded as CONDITIONAL rather than picking one branch. Under
# the build list this no longer affects scope -- unlisted is OFF either way,
# and a listed one is forced ON, so a missing dependency fails configure.
seen = {}
for name, dflt in parse(src):
    seen.setdefault(name, set()).add(dflt)
for name in sorted(seen):
    d = seen[name]
    print(name, d.pop() if len(d) == 1 else 'CONDITIONAL')
PYEOF
)

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fetch_cmakelists() {   # $1 = tag, $2 = destination
  local url="https://raw.githubusercontent.com/indilib/indi-3rdparty/$1/CMakeLists.txt"
  curl -fsSL -o "$2" "$url" \
    || { echo "ERROR: could not fetch $url" >&2; return 1; }
  # An HTML error page is a 200 on some proxies; a CMakeLists without a
  # single option() in it means we parsed the wrong thing, not that upstream
  # removed them all.
  grep -q 'option(' "$2" \
    || { echo "ERROR: $url has no option() lines -- fetched the wrong content" >&2; return 1; }
}

case "$MODE" in
  tag)
    echo "upstream tag:    $ARG" >&2
    command -v curl >/dev/null 2>&1 || { echo "ERROR: curl is required to check a tag" >&2; exit 1; }
    fetch_cmakelists "$ARG" "$WORK/CMakeLists.txt" || exit 1
    CML="$WORK/CMakeLists.txt"
    ;;
  file)
    test -f "$ARG" || { echo "ERROR: $ARG not found" >&2; exit 1; }
    echo "upstream source: $ARG" >&2
    CML="$ARG"
    ;;
esac

python3 -c "$PARSE_PY" "$CML" > "$WORK/upstream.txt"
UP_N=$(wc -l < "$WORK/upstream.txt")
[ "$UP_N" -gt 0 ] || { echo "ERROR: parsed zero WITH_ options from $CML" >&2; exit 1; }

if [ "$REGEN" -eq 1 ]; then
  {
    echo "# Upstream indilib/indi-3rdparty top-level build options, and their"
    echo "# DEFAULTS, as last REVIEWED by this project. Generated by"
    echo "# scripts/check-upstream-options.sh --regenerate. Records upstream"
    echo "# only: what we build is the drivers-on list in the two packagings."
    echo "# Regenerate after deciding on each reported option, not before."
    echo "#"
    echo "# source: ${MODE}=${ARG}"
    echo ""
    cat "$WORK/upstream.txt"
  } > "$SNAPSHOT"
  echo "wrote $SNAPSHOT ($UP_N options)" >&2
  echo "REGENERATED"
  exit 0
fi

# ------------------------------------------------------- our build lists
on_list() {   # $1 = packaging file; the names between the drivers-on markers
  sed -n '/BEGIN drivers-on/,/END drivers-on/p' "$1" \
    | grep -vE '^[[:space:]]*#' \
    | grep -oE 'WITH_[A-Za-z0-9_-]+' | LC_ALL=C sort -u
}
test -f "$SPEC"  || { echo "ERROR: $SPEC not found" >&2; exit 1; }
test -f "$RULES" || { echo "ERROR: $RULES not found" >&2; exit 1; }
on_list "$SPEC"  > "$WORK/on-rpm.txt"
on_list "$RULES" > "$WORK/on-deb.txt"

test -f "$SNAPSHOT" || { echo "ERROR: $SNAPSHOT not found -- create it with --regenerate once, after reviewing the current option set" >&2; exit 1; }
grep -vE '^\s*(#|$)' "$SNAPSHOT" | LC_ALL=C sort > "$WORK/snapshot.txt"
SNAP_N=$(wc -l < "$WORK/snapshot.txt")

echo "############ upstream options: $UP_N declared, $SNAP_N reviewed, $(wc -l < "$WORK/on-rpm.txt") built ############"
FAIL=0
fail() { echo "  *** FAIL: $* ***"; FAIL=1; }
pass() { echo "  PASS: $*"; }
REPORT="$WORK/report.txt"; : > "$REPORT"
report() { echo "  REVIEW: $*"; echo "- $*" >> "$REPORT"; }

awk '{print $1}' "$WORK/upstream.txt" | LC_ALL=C sort > "$WORK/up-names.txt"

# ------------------------------------------------------------------- CHECK 1
echo
echo "--- CHECK 1: the spec and the Debian rules build the same list ---"
if [ ! -s "$WORK/on-rpm.txt" ] || [ ! -s "$WORK/on-deb.txt" ]; then
  fail "a packaging has no drivers-on list (spec: $(wc -l < "$WORK/on-rpm.txt"), rules: $(wc -l < "$WORK/on-deb.txt") names)"
  echo "         Each must name its options between 'BEGIN drivers-on' and 'END drivers-on'."
elif LC_ALL=C diff -q "$WORK/on-rpm.txt" "$WORK/on-deb.txt" >/dev/null; then
  pass "$(wc -l < "$WORK/on-rpm.txt") options listed, identical in the spec and the Debian rules"
else
  fail "the spec and the Debian rules build different options"
  LC_ALL=C diff "$WORK/on-rpm.txt" "$WORK/on-deb.txt" | sed 's/^/         /'
fi

# ------------------------------------------------------------------- CHECK 2
echo
echo "--- CHECK 2: every listed option is declared upstream ---"
MISSING=$(LC_ALL=C comm -23 "$WORK/on-rpm.txt" "$WORK/up-names.txt")
if [ -n "$MISSING" ]; then
  for o in $MISSING; do
    fail "$o is on the build list but upstream no longer declares it"
    echo "         Withdrawn or renamed upstream. The build would fail on it too."
    echo "         Find what replaced it, then update both lists and the packages."
  done
else
  pass "every listed option resolves against upstream's own option list"
fi

# ------------------------------------------------------------------- CHECK 3
echo
echo "--- CHECK 3: the build's name grep sees every option the parser does ---"
for f in "$SPEC" "$RULES"; do
  if grep -qF -- "$NAME_PATTERN" "$f"; then
    pass "$(basename "$f") runs the expected name grep"
  else
    fail "$(basename "$f") does not contain the name grep this check tests"
    echo "         Expected, verbatim: $NAME_PATTERN"
  fi
done
grep -oE "$NAME_PATTERN" "$CML" | grep -oE 'WITH_[A-Za-z0-9_-]+' | LC_ALL=C sort -u > "$WORK/grep-names.txt"
if LC_ALL=C diff -q "$WORK/grep-names.txt" "$WORK/up-names.txt" >/dev/null; then
  pass "grep and parser agree: $(wc -l < "$WORK/grep-names.txt") option names"
else
  fail "the build's name grep and the parser disagree on this CMakeLists.txt"
  echo "         An option the grep misses is never passed OFF and builds at its"
  echo "         upstream default. Likely an option( split across lines. (< grep, > parser)"
  LC_ALL=C diff "$WORK/grep-names.txt" "$WORK/up-names.txt" | grep '^[<>]' | sed 's/^/         /'
fi

# --------------------------------------------------- REPORT: since review
echo
echo "--- changes since the last reviewed surface (reported, not failed) ---"
awk '{print $1}' "$WORK/snapshot.txt" | LC_ALL=C sort > "$WORK/snap-names.txt"
for o in $(LC_ALL=C comm -23 "$WORK/up-names.txt" "$WORK/snap-names.txt"); do
  d=$(awk -v o="$o" '$1==o {print $2}' "$WORK/upstream.txt")
  report "NEW: \`$o\` (upstream default $d) -- not built: not on the build list"
done
for o in $(LC_ALL=C comm -13 "$WORK/up-names.txt" "$WORK/snap-names.txt"); do
  # A listed one is CHECK 2's failure, not a report.
  LC_ALL=C grep -qx -- "$o" "$WORK/on-rpm.txt" && continue
  report "GONE: \`$o\` is no longer declared upstream -- was not built; nothing to change"
done
while read -r name dflt; do
  snap=$(awk -v o="$name" '$1==o {print $2}' "$WORK/snapshot.txt")
  [ -n "$snap" ] && [ "$snap" != "$dflt" ] || continue
  if LC_ALL=C grep -qx -- "$name" "$WORK/on-rpm.txt"; then
    report "CHANGED: \`$name\` default $snap -> $dflt -- built regardless (on the build list)"
  else
    report "CHANGED: \`$name\` default $snap -> $dflt -- not built regardless (not on the build list)"
  fi
done < "$WORK/upstream.txt"
[ -s "$REPORT" ] || echo "  nothing: upstream's option surface matches the last review"

echo
echo "--- scope (read from the packaging) ---"
printf '  listed, built:                     %3d\n' "$(wc -l < "$WORK/on-rpm.txt")"
printf '  declared upstream, not built:      %3d\n' "$(LC_ALL=C comm -23 "$WORK/up-names.txt" "$WORK/on-rpm.txt" | wc -l)"

if [ -n "$REPORT_FILE" ] && [ -s "$REPORT" ]; then
  {
    echo "Upstream \`indilib/indi-3rdparty\` build options differ from the last reviewed"
    echo "surface (\`core/3rdparty-upstream-options.txt\`), checked against ${MODE} \`${ARG}\`."
    echo "**None of this changes what is built**: unlisted options are passed OFF."
    echo
    cat "$REPORT"
    echo
    echo "To review: for each NEW driver, either add it -- its option to the drivers-on"
    echo "list in BOTH \`core/rpm/indi-stable-3rdparty-drivers.spec\` and"
    echo "\`core/deb-3rdparty-drivers/rules\`, plus its package on both sides, built and"
    echo "verified on both distros -- or decline it. Then run"
    echo "\`bash scripts/check-upstream-options.sh <tag> --regenerate\` and commit the"
    echo "result, which marks the surface reviewed and stops this report."
  } > "$REPORT_FILE"
fi

# ---------------------------------------------------------------- CONTROL
# A check that passes by parsing nothing is worthless -- LESSONS_LEARNED.md
# #1. Each control plants one fault and requires the right verdict: the
# failures must fail, the reports must report WITHOUT failing (that they no
# longer block the release is the point of the build list), and a clean
# input must produce nothing at all.
if [ "$SKIP_CONTROLS" = "1" ]; then
  echo
  echo "--- CONTROLS SKIPPED (SKIP_CONTROLS=1) ---"
else
echo
echo "--- CONTROLS: plant a change of each kind and require the right verdict ---"
CTL="$WORK/ctl"; mkdir -p "$CTL"

# A snapshot and packagings of our own, so the controls cannot be broken by a
# legitimate scope change. WITH_SHIPPED is the only listed option.
cat > "$CTL/snapshot.txt" <<'CTLEOF'
WITH_KEPT ON
WITH_SHIPPED ON
WITH_SLEEPER OFF
WITH_RETIRED ON
CTLEOF
make_pkg() {   # $1 = path, $2 = extra listed name or empty, $3 = 1 to omit the grep
  {
    [ "${3:-0}" = 1 ] || printf "_upstream=\$(grep -oE '%s' CMakeLists.txt)\n" "$NAME_PATTERN"
    echo "# BEGIN drivers-on -- WITH_COMMENTED in a comment must not count"
    echo "	WITH_SHIPPED \\"
    [ -n "${2:-}" ] && echo "	$2 \\"
    echo "# END drivers-on"
    echo "WITH_OUTSIDE is outside the markers and must not count"
  } > "$1"
}
make_pkg "$CTL/spec"; make_pkg "$CTL/rules"
CLEAN='option(WITH_KEPT "kept" On)
option(WITH_SHIPPED "shipped" On)
option(WITH_SLEEPER "sleeper" Off)
option(WITH_RETIRED "retired" On)'

ctl_run() {   # $1 = CMakeLists text; sets $out and $rc
  printf '%s\n' "$1" > "$CTL/CMakeLists.txt"
  : > "$CTL/report.md"
  out=$(SNAPSHOT="$CTL/snapshot.txt" SPEC="$CTL/spec" RULES="$CTL/rules" \
        REPORT_FILE="$CTL/report.md" SKIP_CONTROLS=1 bash "$0" --file "$CTL/CMakeLists.txt" 2>&1)
  rc=$?
}
ctl_die() { echo "$out"; echo "CONTROL FAILED: $*" >&2; exit 1; }

# 1. A new default-On option -- the WITH_SCOPELINK / WITH_TYR shape.
ctl_run "$CLEAN
option(WITH_INTRUDER \"brand new, default on\" On)"
[ "$rc" -eq 0 ] || ctl_die "a new upstream option FAILED the check; it must only be reported."
grep -q "NEW: \`WITH_INTRUDER\` (upstream default ON) -- not built" <<<"$out" \
  || ctl_die "a new default-On option was NOT reported."
grep -q 'WITH_INTRUDER' "$CTL/report.md" || ctl_die "the new option is missing from REPORT_FILE, so CI would open no issue."
echo "  CONTROL: new default-On option reported as not built, release not blocked, issue body written"

# 2. The parenthesis-in-description case the first grep attempt got wrong.
ctl_run 'option(WITH_KEPT "kept" On)
option(WITH_SHIPPED "shipped" On)
option(WITH_RETIRED "retired" On)
option(WITH_SLEEPER "Install Something (Raspberry PI)" Off)'
grep -qE 'CHANGED: `WITH_SLEEPER`|NEW: `WITH_SLEEPER`' <<<"$out" \
  && ctl_die "an option whose description contains ')' was misread; the parser has regressed."
echo "  CONTROL: default read correctly past a ')' inside the description"

# 3. A default flipped Off -> On: reported, and correctly said not to matter.
ctl_run 'option(WITH_KEPT "kept" On)
option(WITH_SHIPPED "shipped" On)
option(WITH_RETIRED "retired" On)
option(WITH_SLEEPER "sleeper, now on" On)'
[ "$rc" -eq 0 ] || ctl_die "a flipped default FAILED the check; it must only be reported."
grep -q 'CHANGED: `WITH_SLEEPER` default OFF -> ON -- not built regardless' <<<"$out" \
  || ctl_die "a default flipped Off->On was NOT reported as not built."
echo "  CONTROL: flipped default reported, not failed, and named as not built"

# 4. A LISTED option withdrawn upstream must fail.
ctl_run 'option(WITH_KEPT "kept" On)
option(WITH_SLEEPER "sleeper" Off)
option(WITH_RETIRED "retired" On)'
[ "$rc" -ne 0 ] || ctl_die "a listed option missing upstream did NOT fail."
grep -q 'WITH_SHIPPED is on the build list but upstream no longer declares it' <<<"$out" \
  || ctl_die "the withdrawn listed option was not named."
echo "  CONTROL: listed option withdrawn upstream fails"

# 5. An UNLISTED option withdrawn upstream is only reported.
ctl_run 'option(WITH_KEPT "kept" On)
option(WITH_SHIPPED "shipped" On)
option(WITH_SLEEPER "sleeper" Off)'
[ "$rc" -eq 0 ] || ctl_die "an unlisted option withdrawn upstream FAILED; it must only be reported."
grep -q 'GONE: `WITH_RETIRED`' <<<"$out" || ctl_die "the withdrawn unlisted option was NOT reported."
echo "  CONTROL: unlisted option withdrawn upstream reported, not failed"

# 6. The two packagings' lists disagreeing must fail; and the markers must
#    bound the list (the comment and outside names must not leak in).
make_pkg "$CTL/rules" WITH_KEPT
ctl_run "$CLEAN"
[ "$rc" -ne 0 ] || ctl_die "divergent build lists did NOT fail."
grep -q 'the spec and the Debian rules build different options' <<<"$out" \
  || ctl_die "divergent build lists were not named."
grep -qE 'WITH_COMMENTED|WITH_OUTSIDE' <<<"$out" \
  && ctl_die "a name in a comment or outside the markers was read as listed."
make_pkg "$CTL/rules"
echo "  CONTROL: spec and Debian rules listing different options fails"

# 7. An option( split across lines -- invisible to the build's grep -- fails.
ctl_run "$CLEAN
option(
    WITH_SPLIT \"split across lines\" On)"
[ "$rc" -ne 0 ] || ctl_die "an option the build's grep cannot see did NOT fail."
grep -q '> WITH_SPLIT' <<<"$out" || ctl_die "the option the grep missed was not named."
echo "  CONTROL: option split across lines (missed by the build's grep) fails"

# 8. A packaging that does not run the grep this check tests must fail.
make_pkg "$CTL/spec" "" 1
ctl_run "$CLEAN"
[ "$rc" -ne 0 ] || ctl_die "a packaging without the expected name grep did NOT fail."
make_pkg "$CTL/spec"
echo "  CONTROL: a packaging not running the tested name grep fails"

# 9. NEGATIVE control: an unchanged surface must pass, report nothing, and
#    write no issue body.
ctl_run "$CLEAN"
[ "$rc" -eq 0 ] || ctl_die "an UNCHANGED surface failed. A check that flags everything is as useless as one that flags nothing."
grep -qE 'FAIL|REVIEW' <<<"$out" && ctl_die "clean input produced a FAIL or REVIEW line."
[ -s "$CTL/report.md" ] && ctl_die "clean input wrote an issue body."
echo "  CONTROL: an unchanged surface passes with nothing reported"
fi

echo
echo "==================================================================="
if [ "$FAIL" -ne 0 ]; then
  echo "BUILD LIST CHECK FAILED -- the build would not build what it says."
  echo "Fix the packaging; regenerating the snapshot does not fix any of these."
  echo "==================================================================="
  exit 1
fi
if [ -s "$REPORT" ]; then
  echo "OK, with $(wc -l < "$REPORT") upstream change(s) to review. Nothing new is built."
else
  echo "OK: lists agree, grep matches parser, surface matches the last review."
fi
echo "==================================================================="
exit 0
