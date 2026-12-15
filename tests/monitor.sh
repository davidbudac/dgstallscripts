#!/bin/sh
# Tests for sh/monitor.sh. Usage: sh tests/monitor.sh      (tests/run.sh runs it too and counts its lines)
#
#   Runs the monitor against the text alert log tests/fixtures/logs/alert_list.log, with DGR_NOW moving the clock, no sqlplus, and stubs for
#   ssh (runs the command here), scp (copies here), mailx and sendmail (each mail kept in a directory) and uname. The PATH holds only links to the basic
#   utilities and the stubs, so no real mailer or remote host is ever reached.
#   - no episode in the lookback: no mail, no state change; an episode not settled yet (15 minutes after its end not reached): no mail, looked at next run
#   - a settled episode: one mail, the report of both sides attached, the body holds the episode as `collect.sh list` describes it and the bundles
#   - the next run: no second mail; a later run whose lookback cuts through the mailed episode: no mail either
#   - the first run with several episodes: one mail, one report holding every episode
#   - an episode whose return comes later: held until the return is logged, or 65 minutes after its first line; an outage of hours: mailed once
#   - a standby that cannot be reached: the mail still goes, with the primary side only, and says so
#   - a mail that fails: the watermark stays, the next run mails the episode
#   - collect.sh list failing: one mail, none the next run, one when it works again
#   - AIX: a MIME message to sendmail whose attachment decodes to the report
#   - a lock held by a live run stops the next one; a lock left by a run that is gone is taken over
# Output as in run.sh: "ok", "FAIL" or "skip" and the name; the exit status is 0 only when nothing failed.

T=$(cd "$(dirname "$0")" && pwd); R=$(dirname "$T")
W=${TMPDIR:-/tmp}/dgr-mon.$$; mkdir -p "$W" || exit 1
W=$(cd "$W" && pwd)
trap 'rm -rf "$W"' 0 1 2 15
PASS=0 NFAIL=0 NSKIP=0
pass() { PASS=$((PASS + 1)); echo "ok    $1"; }
fail() { NFAIL=$((NFAIL + 1)); echo "FAIL  $1"; [ -z "$2" ] || echo "$2" | sed 's/^/          /'; }
skip() { NSKIP=$((NSKIP + 1)); echo "skip  $1"; }
has() { if grep -qF -- "$2" "$1" 2>/dev/null; then pass "$3"; else fail "$3" "no line holds: $2"; fi; }   # file, fixed string, name
eq() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3" "got '$1', want '$2'"; fi; }
summary() { echo; echo "$PASS passed, $NFAIL failed, $NSKIP skipped"; [ "$NFAIL" -eq 0 ]; }
DASH=; [ -x /bin/dash ] && DASH=/bin/dash
HAVE_PY=0; command -v python3 >/dev/null 2>&1 && HAVE_PY=1

# the PATH of the tests: basic utilities and the stubs, nothing else (no real ssh, scp, mailx or sendmail)
B=$W/bin; mkdir -p "$B"
for u in sh awk sed grep cut tr sort uniq head tail wc cat date hostname find touch basename dirname ls rm mkdir cp mv env base64 sleep; do p=$(command -v $u) && ln -sf "$p" "$B/$u"; done
cat > "$B/uname" <<'EOF'
#!/bin/sh
echo "${STUB_OS:-Linux}"
EOF
cat > "$B/ssh" <<'EOF'
#!/bin/sh
echo "ssh $*" >> "$STUB_CALLS"
while [ $# -gt 0 ]; do case $1 in -o) shift 2 ;; *) break ;; esac; done
shift
[ "${STUB_SSH:-ok}" = fail ] && { echo "ssh: connect to host stby-host port 22: Connection timed out" >&2; exit 255; }
exec sh -c "$1"
EOF
cat > "$B/scp" <<'EOF'
#!/bin/sh
echo "scp $*" >> "$STUB_CALLS"
while [ $# -gt 0 ]; do case $1 in -o) shift 2 ;; *) break ;; esac; done
[ "${STUB_SSH:-ok}" = fail ] && { echo "ssh: connect to host stby-host port 22: Connection timed out" >&2; exit 1; }
exec cp "${1#*:}" "$2"
EOF
cat > "$B/mailx" <<'EOF'
#!/bin/sh
[ "${STUB_MAIL_RC:-0}" = 0 ] || { cat > /dev/null; exit "$STUB_MAIL_RC"; }
n=$(ls "$STUB_MAIL" 2>/dev/null | wc -l | tr -d ' '); d=$STUB_MAIL/$((n + 1)); mkdir -p "$d"
printf '%s\n' "$@" > "$d/args"; cat > "$d/body"
while [ $# -gt 0 ]; do [ "$1" = -a ] && cp "$2" "$d/"; shift; done
exit 0
EOF
cat > "$B/sendmail" <<'EOF'
#!/bin/sh
n=$(ls "$STUB_MAIL" 2>/dev/null | wc -l | tr -d ' '); d=$STUB_MAIL/$((n + 1)); mkdir -p "$d"
printf '%s\n' "$@" > "$d/args"; cat > "$d/message"
EOF
chmod +x "$B"/uname "$B"/ssh "$B"/scp "$B"/mailx "$B"/sendmail

L=$W/logs; mkdir -p "$L"; cp -R "$T/fixtures/logs/." "$L/"
# conf NAME [extra lines]: a configuration whose standby is this machine (through the ssh stub) and whose logs are the fixtures
conf() {
  f=$W/$1.conf; shift
  { echo "MAIL_TO=\"dba@example.com oncall@example.com\""
    echo "STANDBY_HOST=stby-host"
    echo "STANDBY_DIR=$R"
    echo "STANDBY_WORK=$W/remote"
    echo "STANDBY_OPTS=\"-t $L/trace -a $L/alert_list.log -l $L/listener.log\""
    echo "PRIMARY_OPTS=\"-t $L/trace -a $L/alert_list.log -l $L/listener_primary.log\""
    echo "LIST_OPTS=\"-a $L/alert_list.log\""
    echo "SENDMAIL=$B/sendmail"
    for x in "$@"; do echo "$x"; done; } > "$f"; }
# mon SHELL CONF NOW [VAR=value ...]: one run; its status in $W/rc
mon() { s=$1 c=$2 n=$3; shift 3
  (cd "$L" && env PATH="$B" SQLPLUS="$W/no-such-sqlplus" STUB_CALLS="$W/calls" STUB_MAIL="$W/mail.$c" DGR_NOW="$n" "$@" "$s" "$R/sh/monitor.sh" -f "$W/$c.conf" > "$W/out" 2>&1); echo $? > "$W/rc"; }
nmail() { ls "$W/mail.$1" 2>/dev/null | wc -l | tr -d ' '; }

for SH in sh $DASH; do
  X=$(basename "$SH")
  for SH2 in sh $DASH; do "$SH2" -n "$R/sh/monitor.sh" 2>/dev/null || fail "monitor.sh does not parse under $SH2"; done
  rm -rf "$W"/work* "$W"/mail.* "$W/remote" "$W/calls"

  # ---- one episode, step by step: 2026-11-06 20:38:07 to 20:53:27 (back to SYNCHRONIZED), window 20:33 to 20:59
  conf a "WORK_DIR=$W/work_a"
  mon "$SH" a 2026-11-06T20:00:00
  eq "$(cat "$W/rc")/$(nmail a)" "0/0" "monitor ($X): no episode in the lookback: exit 0, no mail"
  [ ! -f "$W/work_a/watermark" ] && pass "monitor ($X): ... and no watermark" || fail "monitor ($X): a watermark without an episode"
  mon "$SH" a 2026-11-06T21:00:00
  eq "$(cat "$W/rc")/$(nmail a)" "0/0" "monitor ($X): an episode that ended 7 minutes ago is not settled: no mail"
  has "$W/work_a/monitor.log" 'episode from 2026-11-06 20:38:07 is not settled yet (last line 2026-11-06 20:53:27): looked at again next run' "monitor ($X): ... the log says it is looked at next run"
  mon "$SH" a 2026-11-06T21:10:00
  eq "$(cat "$W/rc")/$(nmail a)" "0/1" "monitor ($X): 15 minutes after its end the episode is mailed, once"
  M=$W/mail.a/1
  has "$M/args" 'dgstallscripts: stall episode on ' "monitor ($X): the subject names the episode"
  has "$M/args" ' at 2026-11-06 20:38:07' "monitor ($X): ... and its first line"
  [ "$(tail -2 "$M/args" | tr '\n' ' ')" = "dba@example.com oncall@example.com " ] && pass "monitor ($X): every address of MAIL_TO is a recipient" || fail "monitor ($X): recipients" "$(cat "$M/args")"
  has "$M/args" '-a' "monitor ($X): Linux: the report is attached with mailx -a"
  [ -f "$M/dgr_report_20261106_2033.html" ] && pass "monitor ($X): the attachment is the report of the episode" || fail "monitor ($X): no report attached" "$(ls "$M")"
  n=$(grep -c '^<script type="text/plain" class="dgr-bundle" data-file="dgr_\(primary\|standby\)_20261106_2033.jsonl"' "$M/dgr_report_20261106_2033.html")
  eq "$n" 2 "monitor ($X): the report holds the primary and the standby bundle"
  has "$M/body" 'Episode 1: 2026-11-06 20:38:07 to 2026-11-06 20:53:27, 3 lines: ORA-16198; LAD:2 UNSYNCHRONIZED (no connection)' "monitor ($X): the body describes the episode as collect.sh list does"
  has "$M/body" '  suggested window: 2026-11-06 20:33 to 2026-11-06 20:59' "monitor ($X): ... with its window"
  has "$M/body" '  still held on this host: ASH (in memory): not checked (sqlplus not found)' "monitor ($X): ... and which sources still hold it"
  if grep -q '  \(standby\|primary\) host: sh ' "$M/body"; then fail "monitor ($X): the body holds the collect commands"; else pass "monitor ($X): the body leaves out the collect commands"; fi
  has "$M/body" "  standby bundle: $W/work_a/dgr_standby_20261106_2033.jsonl" "monitor ($X): the body names the standby bundle"
  has "$M/body" 'Attached: dgr_report_20261106_2033.html (' "monitor ($X): the body names the attachment"
  if grep -q '^Run the standby command' "$M/body"; then fail "monitor ($X): the body holds the closing hint of collect.sh list"; else pass "monitor ($X): the body leaves out the closing hint of collect.sh list"; fi
  has "$W/calls" "standby '2026-11-06 20:33' '2026-11-06 20:59'" "monitor ($X): the standby collect runs over ssh with the window"
  has "$W/calls" 'sh sh/collect.sh -N ' "monitor ($X): ... passive (-N)"
  [ ! -f "$W/remote/dgr_standby_20261106_2033.jsonl" ] && pass "monitor ($X): the standby bundle is removed on the standby after the copy" || fail "monitor ($X): the standby bundle is left on the standby"
  eq "$(cat "$W/work_a/watermark")" "2026-11-06 20:53:27" "monitor ($X): the watermark is the end of the mailed episode"
  mon "$SH" a 2026-11-06T22:10:00
  eq "$(cat "$W/rc")/$(nmail a)" "0/1" "monitor ($X): the next run mails nothing"
  # 6 hours on, the lookback starts at 20:41: the episode now starts at its 20:43:12 line, inside the one mailed
  mon "$SH" a 2026-11-07T02:41:00
  eq "$(cat "$W/rc")/$(nmail a)" "0/1" "monitor ($X): a lookback that cuts through the mailed episode mails nothing"
  mon "$SH" a 2026-11-14T00:30:00 LOOKBACK_HOURS=6
  eq "$(nmail a)" 2 "monitor ($X): the next episode (13-14 November, across midnight) is mailed"
  has "$W/mail.a/2/args" ' at 2026-11-13 23:58:19' "monitor ($X): ... with its own first line"

  # ---- the first run, two episodes in the lookback: one mail, one report holding both
  conf b "WORK_DIR=$W/work_b" "LOOKBACK_HOURS=200"
  mon "$SH" b 2026-11-14T00:30:00
  eq "$(cat "$W/rc")/$(nmail b)" "0/1" "monitor ($X): two episodes in one run: one mail"
  has "$W/mail.b/1/args" 'dgstallscripts: 2 stall episodes on ' "monitor ($X): ... the subject counts them"
  A=$(ls "$W/mail.b/1/" | grep '^dgr_report_all_')
  eq "$A" dgr_report_all_20261114_0030.html "monitor ($X): ... the attachment is one report of every episode"
  n=$(grep -c '^<script type="text/plain" class="dgr-bundle"' "$W/mail.b/1/$A" 2>/dev/null)
  eq "$n" 4 "monitor ($X): ... holding the four bundles"
  has "$W/mail.b/1/body" 'A selector at its top switches between the episodes.' "monitor ($X): ... and the body says how to switch"

  # ---- the standby cannot be reached: the primary side only, said in the mail
  conf c "WORK_DIR=$W/work_c"
  mon "$SH" c 2026-11-06T21:10:00 STUB_SSH=fail
  eq "$(cat "$W/rc")/$(nmail c)" "0/1" "monitor ($X): the standby unreachable: the mail still goes"
  has "$W/mail.c/1/body" '  standby bundle: FAILED (ssh status 255): ssh: connect to host stby-host port 22: Connection timed out; the report holds the primary side only' "monitor ($X): ... and says the standby failed, and why"
  n=$(grep -c '^<script type="text/plain" class="dgr-bundle"' "$W/mail.c/1/dgr_report_20261106_2033.html" 2>/dev/null)
  eq "$n" 1 "monitor ($X): ... the report holds the primary bundle"

  # ---- no standby configured
  conf d "WORK_DIR=$W/work_d" "STANDBY_HOST="
  mon "$SH" d 2026-11-06T21:10:00
  has "$W/mail.d/1/body" '  standby bundle: not collected: STANDBY_HOST is not set' "monitor ($X): without STANDBY_HOST only the primary is collected"

  # ---- the mail fails: the episode is mailed by the next run
  conf e "WORK_DIR=$W/work_e"
  mon "$SH" e 2026-11-06T21:10:00 STUB_MAIL_RC=1
  eq "$(cat "$W/rc")/$(nmail e)" "1/0" "monitor ($X): a failed mail: exit 1"
  [ ! -f "$W/work_e/watermark" ] && pass "monitor ($X): ... the watermark does not move" || fail "monitor ($X): the watermark moved after a failed mail"
  has "$W/work_e/monitor.log" 'the mail could not be sent' "monitor ($X): ... the log says so"
  mon "$SH" e 2026-11-06T22:10:00
  eq "$(cat "$W/rc")/$(nmail e)" "0/1" "monitor ($X): ... the next run mails the episode"

  # ---- collect.sh list fails: one mail, then silence, then one when it works again
  conf f "WORK_DIR=$W/work_f" "LIST_OPTS=\"-a $L/no-such-alert.log\""
  mon "$SH" f 2026-11-06T21:10:00
  eq "$(cat "$W/rc")/$(nmail f)" "1/1" "monitor ($X): list fails: exit 1 and one mail"
  has "$W/mail.f/1/args" 'cannot read the alert log' "monitor ($X): ... the subject says the alert log cannot be read"
  has "$W/mail.f/1/body" "list: cannot read $L/no-such-alert.log" "monitor ($X): ... the body quotes collect.sh"
  mon "$SH" f 2026-11-06T22:10:00
  eq "$(nmail f)" 1 "monitor ($X): ... the next failing run sends no mail"
  conf f "WORK_DIR=$W/work_f"
  mon "$SH" f 2026-11-06T23:10:00
  has "$W/mail.f/2/args" 'works again' "monitor ($X): ... and one mail when it works again"
  has "$W/mail.f/3/args" 'stall episode on ' "monitor ($X): ... then the episode it missed, still in the lookback"

  # ---- AIX: a MIME message to sendmail
  conf g "WORK_DIR=$W/work_g" "MAIL_FROM=dgr@example.com"
  mon "$SH" g 2026-11-06T21:10:00 STUB_OS=AIX
  eq "$(cat "$W/rc")/$(nmail g)" "0/1" "monitor ($X): AIX: one message to sendmail"
  has "$W/mail.g/1/args" '-oi' "monitor ($X): ... sendmail -oi"
  has "$W/mail.g/1/message" 'To: dba@example.com, oncall@example.com' "monitor ($X): ... the To header lists every address"
  has "$W/mail.g/1/message" 'From: dgr@example.com' "monitor ($X): ... MAIL_FROM is the sender"
  if [ $HAVE_PY = 1 ]; then
    if python3 - "$W/mail.g/1/message" "$W/work_g/dgr_report_20261106_2033.html" <<'EOF'
import email, sys
m = email.message_from_bytes(open(sys.argv[1], 'rb').read())
parts = [p for p in m.walk() if not p.is_multipart()]
assert m['Subject'].startswith('dgstallscripts: stall episode on '), m['Subject']
assert parts[0].get_content_type() == 'text/plain' and b'Episode 1: 2026-11-06 20:38:07' in parts[0].get_payload(decode=True)
assert parts[1].get_filename() == 'dgr_report_20261106_2033.html'
assert parts[1].get_payload(decode=True) == open(sys.argv[2], 'rb').read()
EOF
    then pass "monitor ($X): AIX: the message parses, its text holds the episode and its attachment decodes to the report"
    else fail "monitor ($X): AIX: the MIME message is wrong"; fi
  else skip "monitor ($X): AIX: python3 not found, the MIME message is not parsed"; fi

  # ---- an outage that goes on for hours: a line every 10 minutes from 10:00 to 13:00, runs every hour with a 3-hour lookback: mailed once, at 11:00
  #      (its window was shortened to 10:00 + 30 minutes, so it no longer moves), and never again while the lines go on or the lookback slides along them
  awk 'BEGIN { for (m = 0; m <= 180; m += 10) printf "2026-11-20T%02d:%02d:00.000000+01:00\nLGWR (PID:4242): ORA-16198: Received timed out error from KSR\n", 10 + int(m / 60), m % 60 }' > "$L/alert_chain.log"
  conf k "WORK_DIR=$W/work_k" "LOOKBACK_HOURS=3" "STANDBY_HOST=" "LIST_OPTS=\"-a $L/alert_chain.log\"" "PRIMARY_OPTS=\"-t $L/trace -a $L/alert_chain.log -l $L/listener_primary.log\""
  for h in 10 11 12 13 14 15 16 17; do mon "$SH" k "2026-11-20T$h:00:00"; echo "$h $(nmail k)" >> "$W/k.$X"; done
  eq "$(tr '\n' ' ' < "$W/k.$X")" "10 0 11 1 12 1 13 1 14 1 15 1 16 1 17 1 " "monitor ($X): an outage of hours is mailed once, by the first run after its (shortened) window, and never again"
  has "$W/mail.k/1/body" 'the suggested window was shortened to end 30 minutes after it' "monitor ($X): ... the body carries the note on the shortened window"

  # ---- the return comes later: held until it is logged (or 65 minutes after the first line), so the mail carries it
  { printf '2026-11-21T10:00:00.000000+01:00\nLGWR (PID:4242): ORA-16198: Received timed out error from KSR\n'
    printf '2026-11-21T10:00:01.000000+01:00\nLGWR (PID:4242): LAD:2 is UNSYNCHRONIZED\n'
    printf '2026-11-21T10:40:00.000000+01:00\nLGWR (PID:4242): LAD:2 is SYNCHRONIZED\n'
    printf '2026-11-21T14:00:00.000000+01:00\nLGWR (PID:4242): ORA-16198: Received timed out error from KSR\n'
    printf '2026-11-21T14:00:01.000000+01:00\nLGWR (PID:4242): LAD:2 is UNSYNCHRONIZED\n'; } > "$L/alert_ret.log"
  conf r "WORK_DIR=$W/work_r" "STANDBY_HOST=" "LIST_OPTS=\"-a $L/alert_ret.log\"" "PRIMARY_OPTS=\"-t $L/trace -a $L/alert_ret.log -l $L/listener_primary.log\""
  for t in 10:30 10:50 11:00 14:30 15:00 15:10; do mon "$SH" r "2026-11-21T$t:00"; echo "$t $(nmail r)" >> "$W/r.$X"; done
  eq "$(tr '\n' ' ' < "$W/r.$X")" "10:30 0 10:50 0 11:00 1 14:30 1 15:00 1 15:10 2 " "monitor ($X): no mail before the return (10:40) is logged and 15 minutes old; one that does not return is mailed 65 minutes after its first line"
  has "$W/mail.r/1/body" '  back to SYNCHRONIZED at 2026-11-21 10:40:00' "monitor ($X): ... the first mail carries the return"
  has "$W/mail.r/2/body" '  no return to SYNCHRONIZED found in the log' "monitor ($X): ... the second says there is no return"

  # ---- the lock
  conf h "WORK_DIR=$W/work_h"
  mkdir -p "$W/work_h/.lock"; sleep 30 & SP=$!; echo $SP > "$W/work_h/.lock/pid"
  mon "$SH" h 2026-11-06T21:10:00
  eq "$(cat "$W/rc")/$(nmail h)" "0/0" "monitor ($X): a run that holds the lock stops the next one"
  has "$W/work_h/monitor.log" "another run (pid $SP) is still going" "monitor ($X): ... and says so in the log"
  kill $SP 2>/dev/null; wait $SP 2>/dev/null
  mon "$SH" h 2026-11-06T21:10:00
  eq "$(cat "$W/rc")/$(nmail h)" "0/1" "monitor ($X): the lock of a run that is gone is taken over"
  [ ! -d "$W/work_h/.lock" ] && pass "monitor ($X): ... and removed at the end" || fail "monitor ($X): the lock is left behind"
done
[ -n "$DASH" ] || skip "monitor.sh under dash: /bin/dash not found"

# the configuration example is valid shell, and the monitor refuses a configuration without MAIL_TO
sh -n "$R/monitor.conf.example" 2>/dev/null && pass "monitor.conf.example parses" || fail "monitor.conf.example does not parse"
echo "WORK_DIR=$W/work_z" > "$W/z.conf"
env PATH="$B" sh "$R/sh/monitor.sh" -f "$W/z.conf" > "$W/out" 2>&1; rc=$?
eq "$rc" 1 "monitor: no MAIL_TO: exit 1"
has "$W/out" 'MAIL_TO is not set' "monitor: ... and says so"
printf 'MAIL_TO=x@example.com\nLOOKBACK_HOURS=2\nWORK_DIR=%s/work_z\n' "$W" > "$W/z.conf"
env PATH="$B" sh "$R/sh/monitor.sh" -f "$W/z.conf" > "$W/out" 2>&1; rc=$?
eq "$rc" 1 "monitor: LOOKBACK_HOURS under 3: exit 1"
printf 'MAIL_TO=x@example.com\nWORK_DIR=%s/work_y\nSTANDBY_HOST=\nLIST_OPTS="-a %s/alert_list.log"\n' "$W" "$L" > "$W/y.conf"
(cd "$W" && env PATH="$B" SQLPLUS="$W/no-such-sqlplus" STUB_MAIL="$W/mail.y" DGR_NOW=2026-11-06T20:00:00 ${DASH:-sh} "$R/sh/monitor.sh" -f y.conf > "$W/out" 2>&1); rc=$?
eq "$rc" 0 "monitor: a configuration file named without a directory (-f y.conf) is read from the current directory"

summary
