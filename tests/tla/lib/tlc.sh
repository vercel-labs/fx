# shellcheck shell=sh
# Shared TLC helpers for the check.sh scripts under tests/tla/. Source it:
#
#   CDPATH='' cd -- "$(dirname -- "$0")/."
#   . ../lib/tlc.sh
#
# tlc_find sets $tlc_java and $tlc_jar, or exits 2 with a message. It uses
# TLA2TOOLS_JAR, or ~/.local/share/tla/tla2tools.jar, and the first working
# Java in JAVA_HOME, Homebrew's OpenJDK, and PATH. ../README.md lists the
# requirements.
#
# tlc_verdicts reads one check per line from standard input and runs each with
# TLC from the current directory:
#
#   <Spec> <config> <expect> [extra TLC flags...]
#
# <config> names <config>.cfg. <expect> is "-" when the config must pass, the
# name of an invariant or action property that must be violated, "temporal"
# when a temporal property must be violated, "deadlock" when TLC must reach
# a deadlock, or "simulate" when a random simulation (-simulate in the flags)
# must finish without an error. Blank lines and lines starting with # are skipped. Pass config
# names as arguments to run only those checks. It prints one ok or FAIL line
# per check and returns 1 when any check misses its verdict, or when an
# argument names no config. Logs go to $tlc_work, a new private folder that
# mktemp -d makes under FX_TLA_OUT (when set) or TMPDIR for each run, so another user cannot plant a
# file or link where a log will be written.
#
# TLC_WORKERS sets TLC's worker count for every check. When unset (and the row's
# extra flags do not already pass -workers), passing (-), simulation, and
# temporal checks default to auto. Expected-violation checks default to auto
# when <config>.cfg checks no other invariant or property that can race with
# <expect> (no invariants/properties for deadlock; only <expect> and optional
# TypeOK for a named invariant or action property), and to 1 otherwise so TLC
# explores states in a fixed order and always reports the same violated
# property when a config breaks more than one.

# Prints the default -workers value (auto or 1) for a check whose config is
# $1 and expected verdict is $2.
tlc_default_workers() {
    cfg_path="$1"
    expect_verdict="$2"
    case "$expect_verdict" in
    - | simulate | temporal)
        echo auto
        return
        ;;
    esac
    if [ ! -f "$cfg_path" ]; then
        echo 1
        return
    fi
    awk -v expect="$expect_verdict" '
        function is_keyword(tok) {
            return tok == "SPECIFICATION" || tok == "INIT" || tok == "NEXT" ||
                tok == "CONSTANT" || tok == "CONSTANTS" ||
                tok == "INVARIANT" || tok == "INVARIANTS" ||
                tok == "PROPERTY" || tok == "PROPERTIES" ||
                tok == "CONSTRAINT" || tok == "CONSTRAINTS" ||
                tok == "ACTION_CONSTRAINT" || tok == "ACTION_CONSTRAINTS" ||
                tok == "SYMMETRY" || tok == "VIEW" ||
                tok == "CHECK_DEADLOCK" || tok == "ALIAS" ||
                tok == "POSTCONDITION" || tok == "TERMINAL"
        }
        {
            line = $0
            # Strip (* ... *) block comments and \* line comments in order:
            # outside a block comment, whichever marker comes first wins.
            while (1) {
                if (in_comment) {
                    end_pos = index(line, "*)")
                    if (end_pos == 0) { line = ""; break }
                    line = substr(line, end_pos + 2)
                    in_comment = 0
                }
                line_pos = index(line, "\\*")
                start_pos = index(line, "(*")
                if (line_pos > 0 && (start_pos == 0 || line_pos < start_pos)) {
                    line = substr(line, 1, line_pos - 1)
                    break
                }
                if (start_pos == 0) break
                before = substr(line, 1, start_pos - 1)
                after = substr(line, start_pos + 2)
                end_pos = index(after, "*)")
                if (end_pos == 0) {
                    line = before
                    in_comment = 1
                    break
                }
                line = before " " substr(after, end_pos + 2)
            }
            n = split(line, toks, /[ \t\r]+/)
            for (i = 1; i <= n; i++) {
                tok = toks[i]
                if (tok == "") continue
                if (is_keyword(tok)) {
                    if (tok == "INVARIANT" || tok == "INVARIANTS" ||
                        tok == "PROPERTY" || tok == "PROPERTIES") {
                        in_prop = 1
                    } else {
                        in_prop = 0
                    }
                    continue
                }
                if (in_prop) {
                    if (expect == "deadlock") {
                        has_other = 1
                    } else if (tok != expect && tok != "TypeOK") {
                        has_other = 1
                    }
                }
            }
        }
        END { print (has_other ? "1" : "auto") }
    ' "$cfg_path"
}

tlc_find() {
    tlc_jar="${TLA2TOOLS_JAR:-$HOME/.local/share/tla/tla2tools.jar}"
    if [ ! -f "$tlc_jar" ]; then
        echo "tla2tools.jar not found at $tlc_jar (set TLA2TOOLS_JAR)" >&2
        exit 2
    fi
    tlc_java=""
    # /usr/bin/java on macOS is a stub that fails -version without a runtime.
    for candidate in \
        "${JAVA_HOME:+$JAVA_HOME/bin/java}" \
        /opt/homebrew/opt/openjdk/bin/java \
        /usr/local/opt/openjdk/bin/java \
        "$(command -v java 2>/dev/null || true)"; do
        if [ -n "$candidate" ] && [ -x "$candidate" ] && "$candidate" -version >/dev/null 2>&1; then
            tlc_java="$candidate"
            break
        fi
    done
    if [ -z "$tlc_java" ]; then
        echo "no working Java runtime (set JAVA_HOME or brew install openjdk)" >&2
        exit 2
    fi
}

tlc_verdicts() {
    tlc_find
    tlc_base="${TMPDIR:-/tmp}"
    if [ -n "${FX_TLA_OUT:-}" ]; then
        tlc_base="$FX_TLA_OUT"
        case "$tlc_base" in
        -*) tlc_base="./$tlc_base" ;;
        esac
        mkdir -p -- "$tlc_base" || {
            echo "cannot create FX_TLA_OUT folder $tlc_base" >&2
            exit 2
        }
    fi
    tlc_work="$(mktemp -d -- "${tlc_base%/}/fx-tla-$(basename -- "$(pwd)").XXXXXX")" || {
        echo "cannot create a private folder under $tlc_base" >&2
        exit 2
    }
    echo "logs: $tlc_work"
    tlc_status=0
    tlc_ran=""
    while read -r spec config expect flags; do
        case "$spec" in '' | '#'*) continue ;; esac
        if [ "$#" -gt 0 ]; then
            case " $* " in *" $config "*) ;; *) continue ;; esac
        fi
        tlc_ran="$tlc_ran $config"
        log="$tlc_work/$config.log"
        mkdir -p "$tlc_work/$config.tmp"
        workers="${TLC_WORKERS:-}"
        if [ -z "$workers" ]; then
            case " $flags " in
            *" -workers "*) workers="" ;;
            *) workers="$(tlc_default_workers "$config.cfg" "$expect")" ;;
            esac
        fi
        # $flags is split on purpose: it holds zero or more TLC flags.
        # shellcheck disable=SC2086
        # A private java.io.tmpdir per run: TLC unpacks its standard modules
        # there, and concurrent runs sharing one folder can lose them.
        if "$tlc_java" -XX:+UseParallelGC -Xss4m "-Djava.io.tmpdir=$tlc_work/$config.tmp" -cp "$tlc_jar" tlc2.TLC \
            ${workers:+-workers "$workers"} -cleanup -metadir "$tlc_work/$config.states" \
            $flags -config "$config.cfg" "$spec.tla" >"$log" 2>&1; then
            code=0
        else
            code=$?
        fi
        case "$expect" in
        -)
            if [ "$code" -eq 0 ] && grep -q "No error has been found" "$log"; then
                echo "ok    $config: no error"
                continue
            fi
            ;;
        temporal)
            if grep -qE "Temporal properties( .*)? were violated|Temporal property .* was violated" "$log"; then
                echo "ok    $config: temporal property violated, as required"
                continue
            fi
            ;;
        simulate)
            if [ "$code" -eq 0 ] && ! grep -q "^Error:" "$log"; then
                echo "ok    $config: simulation found no error"
                continue
            fi
            ;;
        deadlock)
            if grep -q "Deadlock reached" "$log"; then
                echo "ok    $config: deadlock reached, as required"
                continue
            fi
            ;;
        *)
            if grep -q -E "(Invariant|Action property) $expect is violated" "$log"; then
                echo "ok    $config: $expect violated, as required"
                continue
            fi
            ;;
        esac
        echo "FAIL  $config: expected $expect, TLC exited $code (see $log)"
        if [ -s "$log" ]; then
            tail -n 200 -- "$log"
        fi
        tlc_status=1
    done
    for wanted in "$@"; do
        case "$tlc_ran " in *" $wanted "*) ;; *)
            echo "FAIL  $wanted: no such config"
            tlc_status=1
            ;;
        esac
    done
    return "$tlc_status"
}
