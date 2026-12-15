#!/bin/sh
# Watch the PRIMARY for new stall episodes, collect both sides of each and mail the HTML report. Meant for cron, every hour.
# Unlike collect.sh this script WRITES: its state, the bundles, the reports and a log, all under WORK_DIR (and the standby bundles under STANDBY_WORK
# on the standby until they are copied over). The collections themselves are the usual read-only collect.sh runs, with -N (no live network check).
#
# Usage: sh/monitor.sh -f <config file>          (an example with every setting: monitor.conf.example)
#
# Each run: `collect.sh list -s` over the last LOOKBACK_HOURS hours; an episode is new when its first line is after the watermark (the end of the last
# episode already handled) and settled when nothing can still extend it: 15 minutes have passed since its end (a line within 15 minutes would extend it),
# its window has ended, and the destination is back to SYNCHRONIZED or 65 minutes have passed since the first line (a later return would only shorten
# the window to 30 minutes after the first line); or its window was shortened (it no longer moves). For each new settled episode: the standby bundle over ssh (copied back
# with scp), the primary bundle with -c, one report. Then one mail: the episodes as `collect.sh list` describes them, the report attached (one episode)
# or one report holding every episode (several). The watermark moves only after the mail was handed over, so a failed mail is retried next run.
# A failing `collect.sh list` (database down, a switchover made this host the standby) is mailed once, and once more when it works again.
# Environment: DGR_NOW = "YYYY-MM-DDTHH:MI:SS" instead of the clock (tests); SQLPLUS as for collect.sh.

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 1; }
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/sh/dglib.sh"
CONF=
while getopts f:h opt; do case $opt in f) CONF=$OPTARG ;; *) usage ;; esac; done
[ -n "$CONF" ] || usage
[ -r "$CONF" ] || { echo "monitor.sh: cannot read $CONF" >&2; exit 1; }
case $CONF in */*) ;; *) CONF=./$CONF ;; esac   # . looks a name without a slash up in PATH
exec < /dev/null   # nothing reads the terminal: an env script in the configuration (oraenv) that would ask must not wait for an answer
MAIL_TO= MAIL_FROM= MAIL_METHOD=auto SENDMAIL= STANDBY_HOST= STANDBY_DIR= STANDBY_ENV= STANDBY_WORK= STANDBY_OPTS= PRIMARY_OPTS= LIST_OPTS=
SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=20" WORK_DIR=$HOME/dgr_monitor LOOKBACK_HOURS=6 KEEP_DAYS=30 MAX_ATTACH_KB=15000
. "$CONF"
[ -n "$MAIL_TO" ] || { echo "monitor.sh: MAIL_TO is not set in $CONF" >&2; exit 1; }
[ -z "$STANDBY_HOST" ] || [ -n "$STANDBY_DIR" ] || { echo "monitor.sh: STANDBY_HOST needs STANDBY_DIR (where this directory is on the standby)" >&2; exit 1; }
case $LOOKBACK_HOURS in ''|*[!0-9]*|[0-2]) echo "monitor.sh: LOOKBACK_HOURS needs a whole number of hours, at least 3 (an episode can take more than 2 hours to settle)" >&2; exit 1 ;; esac
case $KEEP_DAYS in ''|*[!0-9]*) echo "monitor.sh: KEEP_DAYS needs a number of days" >&2; exit 1 ;; esac
case $MAX_ATTACH_KB in ''|*[!0-9]*) echo "monitor.sh: MAX_ATTACH_KB needs a number" >&2; exit 1 ;; esac
case $STANDBY_WORK in '') STANDBY_WORK=$STANDBY_DIR/monitor ;; /*) ;; *) STANDBY_WORK=$STANDBY_DIR/$STANDBY_WORK ;; esac
mkdir -p "$WORK_DIR" || { echo "monitor.sh: cannot create $WORK_DIR" >&2; exit 1; }
WORK=$(cd "$WORK_DIR" && pwd)
LOG=$WORK/monitor.log
now() { if [ -n "$DGR_NOW" ]; then echo "$DGR_NOW" | tr T ' '; else date '+%Y-%m-%d %H:%M:%S'; fi; }
log() { printf '%s %s\n' "$(now)" "$*" >> "$LOG"; }
HOST=$(hostname | cut -d. -f1)
WHO="$HOST${ORACLE_SID:+ ($ORACLE_SID)}"

# one run at a time: an hourly run that finds many episodes can outlast the hour
LOCK=$WORK/.lock
TMP=$WORK/.run.$$
if ! mkdir "$LOCK" 2>/dev/null; then
  pid=$(cat "$LOCK/pid" 2>/dev/null)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then log "another run (pid $pid) is still going: this one stops"; exit 0; fi
  if [ -z "$pid" ] && [ -z "$(find "$LOCK" -prune -mtime +0 2>/dev/null)" ]; then log "another run is starting: this one stops"; exit 0; fi
  log "removing the lock of a run that is gone (pid ${pid:-unknown})"
  rm -rf "$LOCK"; mkdir "$LOCK" 2>/dev/null || { log "cannot take the lock $LOCK"; exit 1; }
fi
echo $$ > "$LOCK/pid"
trap 'rm -rf "$LOCK" "$TMP".*' 0
trap 'exit 1' 1 2 15

# ---------------------------------------------------------------- mail
# send_mail SUBJECT BODY-FILE [ATTACHMENT]: mailx -a on Linux; elsewhere (AIX mailx cannot attach) a MIME message to sendmail, else uuencode through mailx
b64() { if command -v base64 >/dev/null 2>&1; then base64 < "$1"
  elif command -v openssl >/dev/null 2>&1; then openssl base64 < "$1"
  else perl -MMIME::Base64 -0777 -ne 'print encode_base64($_)' < "$1"; fi; }
have_b64() { command -v base64 >/dev/null 2>&1 || command -v openssl >/dev/null 2>&1 || command -v perl >/dev/null 2>&1; }
find_sendmail() { [ -z "$SENDMAIL" ] || { [ -x "$SENDMAIL" ] && echo "$SENDMAIL"; return; }
  for s in "$(command -v sendmail 2>/dev/null)" /usr/sbin/sendmail /usr/lib/sendmail; do [ -n "$s" ] && [ -x "$s" ] && { echo "$s"; return 0; }; done; return 1; }
send_mail() {
  m=$MAIL_METHOD
  if [ "$m" = auto ]; then
    if [ "$(uname)" = Linux ]; then m=mailx
    elif find_sendmail >/dev/null && have_b64; then m=sendmail
    else m=uuencode; fi
  fi
  [ -n "$3" ] || [ "$m" = sendmail ] || m=mailx
  case $m in
    mailx) if [ -n "$3" ]; then mailx -s "$1" ${MAIL_FROM:+-r "$MAIL_FROM"} -a "$3" $MAIL_TO < "$2"; else mailx -s "$1" ${MAIL_FROM:+-r "$MAIL_FROM"} $MAIL_TO < "$2"; fi ;;
    uuencode) { cat "$2"; echo; uuencode "$3" "$(basename "$3")"; } | mailx -s "$1" ${MAIL_FROM:+-r "$MAIL_FROM"} $MAIL_TO ;;
    sendmail)
      SM=$(find_sendmail) || { log "mail: sendmail not found"; return 1; }
      BD="dgr-boundary-$$"
      {
        [ -z "$MAIL_FROM" ] || echo "From: $MAIL_FROM"
        echo "To: $(echo $MAIL_TO | sed 's/ /, /g')"
        echo "Subject: $1"
        echo "MIME-Version: 1.0"
        if [ -n "$3" ]; then
          echo "Content-Type: multipart/mixed; boundary=\"$BD\""; echo
          echo "--$BD"; echo "Content-Type: text/plain; charset=UTF-8"; echo "Content-Transfer-Encoding: 8bit"; echo
          cat "$2"; echo
          echo "--$BD"; echo "Content-Type: text/html; charset=UTF-8; name=\"$(basename "$3")\""
          echo "Content-Disposition: attachment; filename=\"$(basename "$3")\""; echo "Content-Transfer-Encoding: base64"; echo
          b64 "$3"
          echo "--$BD--"
        else
          echo "Content-Type: text/plain; charset=UTF-8"; echo "Content-Transfer-Encoding: 8bit"; echo
          cat "$2"
        fi
      } > "$TMP.mime"
      "$SM" -oi $MAIL_TO < "$TMP.mime" ;;
    *) log "mail: MAIL_METHOD must be auto, mailx, sendmail or uuencode, not $m"; return 1 ;;
  esac; }

# ---------------------------------------------------------------- find the episodes
NOW=$(now)
FROM=$(awk -v n="$NOW" -v h="$LOOKBACK_HOURS" "$DATEAWK"'BEGIN { print fmt(ep(n) - h * 3600) }')
WM=$(cat "$WORK/watermark" 2>/dev/null)
sh "$DIR/sh/collect.sh" list -s $LIST_OPTS "$FROM" "$NOW" > "$TMP.cmds" 2> "$TMP.err" < /dev/null
rc=$?
if [ $rc -ne 0 ]; then
  log "collect.sh list failed (status $rc): $(head -3 "$TMP.err" | tr '\n' ' ')"
  if [ ! -f "$WORK/failing" ]; then
    { echo "sh/monitor.sh on $WHO could not read the alert log at $NOW, so it cannot look for stall episodes."
      echo "This mail is sent once; another one follows when it works again. Each run is logged in $LOG."
      echo; echo "collect.sh list said (status $rc):"; sed 's/^/  /' "$TMP.err"
      echo; echo "After a switchover this host is the standby: run the monitor on the new primary instead."; } > "$TMP.body"
    send_mail "dgstallscripts: monitoring on $WHO cannot read the alert log" "$TMP.body" && echo "$NOW" > "$WORK/failing"
  fi
  exit 1
fi
if [ -f "$WORK/failing" ]; then
  log "collect.sh list works again (failing since $(cat "$WORK/failing"))"
  { echo "sh/monitor.sh on $WHO reads the alert log again at $NOW (it could not since $(cat "$WORK/failing"))."
    echo "Episodes that ended while it could not are looked for as far back as LOOKBACK_HOURS ($LOOKBACK_HOURS h)."; } > "$TMP.body"
  send_mail "dgstallscripts: monitoring on $WHO works again" "$TMP.body" && rm -f "$WORK/failing"
fi

# "# Episode N: FIRST to END, ...; window WA to WB[; ...window shortened...]" -> what to do with each, in the order of the log:
#   seen  (first line at or before the watermark: handled before, or the part of a handled episode after the lookback cut it)
#   new   (settled)   wait (not settled: this and the later ones are looked at next run)
awk -v now="$NOW" -v wm="$WM" "$DATEAWK"'
  /^# Episode [0-9]+: / {
    s = $0; sub(/^# Episode [0-9]+: /, "", s); first = substr(s, 1, 19); last = substr(s, 24, 19)
    if (!match($0, /; window [0-9-]+ [0-9:]+ to [0-9-]+ [0-9:]+/)) next
    w = substr($0, RSTART + 9, RLENGTH - 9); wa = substr(w, 1, 16); wb = substr(w, 21, 16)
    short = (index($0, "window shortened") > 0); noret = (index($0, "no return to SYNCHRONIZED") > 0)
    if (stop) next
    if (wm != "" && first <= wm) { print "seen\t" first "\t" last "\t" wa "\t" wb; next }
    if (now >= wb ":00" && (short || (ep(now) >= ep(last) + 900 && (!noret || ep(now) >= ep(first) + 3900)))) print "new\t" first "\t" last "\t" wa "\t" wb
    else { print "wait\t" first "\t" last "\t" wa "\t" wb; stop = 1 } }' "$TMP.cmds" > "$TMP.eps"
# the new watermark: the latest end of the episodes seen or handled now
NWM=$(awk -F'\t' -v wm="$WM" 'BEGIN { m = wm } $1 != "wait" && $3 > m { m = $3 } END { print m }' "$TMP.eps")
awk -F'\t' '$1 == "wait" { print "episode from " $2 " is not settled yet (last line " $3 "): looked at again next run" }' "$TMP.eps" |
  while IFS= read -r l; do log "$l"; done
NNEW=$(grep -c '^new' "$TMP.eps")
if [ "$NNEW" -eq 0 ]; then
  [ "$NWM" = "$WM" ] || echo "$NWM" > "$WORK/watermark"
  find "$WORK" -type f \( -name 'dgr_*' -o -name 'collect_*.log' \) -mtime +"$KEEP_DAYS" -exec rm -f {} \; 2>/dev/null
  exit 0
fi
log "$NNEW new episode(s) from $FROM to $NOW"

# ---------------------------------------------------------------- collect and report each new episode
RUN=$(echo "$NOW" | awk '{ gsub(/[-:]/, ""); sub(/ /, "_"); print substr($0, 1, 13) }')
: > "$TMP.body"; : > "$TMP.all"; NOK=0 ONE=
{ echo "sh/monitor.sh on $WHO found $NNEW new stall episode(s) in its alert log ($FROM to $NOW)."
  echo "Times are the clock time of $HOST."; echo; } >> "$TMP.body"
grep '^new' "$TMP.eps" > "$TMP.new"
exec 3< "$TMP.new"
while IFS='	' read -r _ FIRST LAST WA WB <&3; do
  TAG=$(echo "$WA" | awk '{ gsub(/-/, ""); sub(/ /, "_"); sub(/:/, ""); print }')
  CL=$WORK/collect_$TAG.log; : > "$CL"
  PF=$WORK/dgr_primary_$TAG.jsonl SF=$WORK/dgr_standby_$TAG.jsonl RPT=$WORK/dgr_report_$TAG.html
  rm -f "$PF" "$SF" "$RPT"
  SNOTE="not collected: STANDBY_HOST is not set"
  if [ -n "$STANDBY_HOST" ]; then
    RF=$STANDBY_WORK/dgr_standby_$TAG.jsonl
    RCMD="${STANDBY_ENV:+. $STANDBY_ENV && }cd $STANDBY_DIR && mkdir -p $STANDBY_WORK && sh sh/collect.sh -N $STANDBY_OPTS -o $RF standby '$WA' '$WB'"
    echo "== standby: ssh $STANDBY_HOST $RCMD" >> "$CL"
    ssh $SSH_OPTS "$STANDBY_HOST" "$RCMD" < /dev/null >> "$CL" 2>&1; src=$?
    echo "== status $src; scp $STANDBY_HOST:$RF" >> "$CL"
    if scp $SSH_OPTS "$STANDBY_HOST:$RF" "$SF" < /dev/null >> "$CL" 2>&1 && [ -s "$SF" ]; then
      SNOTE="$SF"; [ $src -eq 0 ] || SNOTE="$SF (collect.sh ended with status $src: its database part failed, see the Coverage table)"
      ssh $SSH_OPTS "$STANDBY_HOST" "rm -f $RF" < /dev/null >> "$CL" 2>&1
    else
      rm -f "$SF"
      SNOTE="FAILED (ssh status $src): $(grep -v '^==' "$CL" | grep -v '^$' | tail -1 | cut -c1-200); the report holds the primary side only"
      log "episode $FIRST: the standby collection failed, see $CL"
    fi
  fi
  echo "== primary" >> "$CL"
  if [ -s "$SF" ]; then (cd "$WORK" && sh "$DIR/sh/collect.sh" -N $PRIMARY_OPTS -c "$SF" -o "$PF" primary "$WA" "$WB" < /dev/null) >> "$CL" 2>&1
  else (cd "$WORK" && sh "$DIR/sh/collect.sh" -N $PRIMARY_OPTS -o "$PF" primary "$WA" "$WB" < /dev/null) >> "$CL" 2>&1; fi
  prc=$?
  if [ -s "$PF" ]; then PNOTE="$PF"; [ $prc -eq 0 ] || PNOTE="$PF (collect.sh ended with status $prc: its database part failed, see the Coverage table)"
  else rm -f "$PF"; PNOTE="FAILED (status $prc), see $CL"; log "episode $FIRST: the primary collection failed, see $CL"; fi
  set --; [ -s "$PF" ] && set -- "$PF"; [ -s "$SF" ] && set -- "$@" "$SF"
  if [ $# -gt 0 ] && sh "$DIR/sh/make_report.sh" -o "$RPT" "$@" >> "$CL" 2>&1; then
    RNOTE=$RPT; NOK=$((NOK + 1)); ONE=$RPT; for b in "$@"; do echo "$b" >> "$TMP.all"; done
  else RNOTE="not built: no bundle"; fi
  # the episode as collect.sh list describes it (with which sources of this host still hold it), without the commands
  sh "$DIR/sh/collect.sh" list $LIST_OPTS "$FIRST" "$FIRST" < /dev/null 2> /dev/null |
    awk '/^Episode / { on = 1 } on && /^  (standby|primary) host: / { next } on && /^(Episode |  )/ { print }' >> "$TMP.body"
  { echo "  primary bundle: $PNOTE"; echo "  standby bundle: $SNOTE"; echo "  report: $RNOTE"; echo; } >> "$TMP.body"
  log "episode $FIRST to $LAST, window $WA to $WB: report $RNOTE"
done
exec 3<&-

ATT=
if [ "$NOK" -eq 1 ]; then ATT=$ONE
elif [ "$NOK" -gt 1 ]; then
  ATT=$WORK/dgr_report_all_$RUN.html
  # shellcheck disable=SC2046
  sh "$DIR/sh/make_report.sh" -o "$ATT" $(cat "$TMP.all") >> "$LOG" 2>&1 || ATT=
fi
if [ -n "$ATT" ]; then
  KB=$(( ($(wc -c < "$ATT") + 1023) / 1024 ))
  if [ "$KB" -le "$MAX_ATTACH_KB" ]; then
    echo "Attached: $(basename "$ATT") ($KB KB), one self-contained page: open it in a browser.$( [ "$NOK" -gt 1 ] && echo " A selector at its top switches between the episodes.")" >> "$TMP.body"
  else
    echo "Not attached: $(basename "$ATT") is $KB KB, more than MAX_ATTACH_KB ($MAX_ATTACH_KB). Copy it from $HOST:$ATT" >> "$TMP.body"; ATT=
  fi
else echo "No report could be built: see the collect logs in $WORK." >> "$TMP.body"; fi
echo "Bundles, reports and logs stay in $HOST:$WORK for $KEEP_DAYS days." >> "$TMP.body"

FIRST1=$(sed -n '1s/^new	\([^	]*\)	.*/\1/p' "$TMP.new")
if [ "$NNEW" -eq 1 ]; then SUBJ="dgstallscripts: stall episode on $WHO at $FIRST1"; else SUBJ="dgstallscripts: $NNEW stall episodes on $WHO, the first at $FIRST1"; fi
if send_mail "$SUBJ" "$TMP.body" "$ATT"; then
  echo "$NWM" > "$WORK/watermark"
  log "mailed to $MAIL_TO: $SUBJ${ATT:+ (attached $(basename "$ATT"))}"
else
  log "the mail could not be sent (status $?): the episodes are collected again next run"
  exit 1
fi
find "$WORK" -type f \( -name 'dgr_*' -o -name 'collect_*.log' \) -mtime +"$KEEP_DAYS" -exec rm -f {} \; 2>/dev/null
exit 0
