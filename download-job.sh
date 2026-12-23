#!/usr/bin/env bash
# Runs one download for the widget: spotdl for Spotify links and search
# queries, yt-dlp for YouTube and SoundCloud links.
#
# Usage: download-job.sh <destination> <url> <format> [<source>] [<bitrate>]
#                         [<long format> <long after>]
#
# <source> is spotify (default), youtube-audio, youtube-video or soundcloud. <bitrate>
# (such as 192k) only applies to spotify; without it spotdl's own config counts.
# SoundCloud tracks longer than <long after> seconds use <long format>.
#
# Exit code 77 means the share needs a login and 69 that the server cannot be
# reached; the widget offers to log in or reconnect and then retries the job.
#
# <destination> is either a local directory or an smb:// URI. SMB targets are
# never written through the gvfs FUSE path (/run/user/$UID/gvfs/...): when
# gvfsd-fuse is not running that path is plain tmpfs, so writes "succeed" but
# only land in RAM. Instead the download goes into a private staging directory
# and the finished files are copied to the share with gio, which talks to
# gvfsd-smb directly.
#
# Every network step retries with a growing pause (see `retry`), so a NAS
# that is waking up, a dropped mount or a brief wifi hiccup no longer fails
# the job outright.
set -u

dest=$1
url=$2
format=$3
source=${4:-spotify}
bitrate=${5:-}
long_format=${6:-}
long_after=${7:-600}
here=$(dirname -- "$(realpath -- "$0")")
template='{artists} - {title}.{output-ext}'

attempts=${SPOTDL_JOB_ATTEMPTS:-4}

# The widget cancels a job with SIGTERM to this script only, so each tool runs
# in its own session and the whole group (ffmpeg included) is stopped with it.
child=0
run() {
  local code
  setsid "$@" </dev/null &
  child=$!
  wait "$child"
  code=$?
  child=0
  return "$code"
}

partial=
stop_child() {
  if [ "$child" -gt 0 ]; then
    kill -TERM -- "-$child" 2>/dev/null
    wait "$child" 2>/dev/null
  fi
  [ -n "$partial" ] && timeout 5 gio remove -f "$partial" 2>/dev/null
  exit 143
}
trap stop_child TERM INT HUP

# spotdl exits 0 even when songs failed, so they are counted from the error
# file: one header line, then one line per song.
download_spotify() {
  local -a tool=(spotdl) args=()
  local python errors status count
  # spotdl-run.py needs the interpreter spotdl was installed with, which is in
  # the shebang of its launcher. Anything unexpected there: plain spotdl.
  python=$(head -c 512 "$(command -v spotdl)" 2>/dev/null | tr -d '\0' | sed -nE '1s/^#! *([^ ]*python[^ ]*).*/\1/p')
  [ -x "$python" ] && tool=("$python" "$here/spotdl-run.py")

  case $format in
    flac | wav) ;;
    *) [ -n "$bitrate" ] && args+=(--bitrate "$bitrate") ;;
  esac

  errors=$(mktemp) || return 1
  run "${tool[@]}" download "$url" \
    --format "$format" \
    --output "$template" \
    --overwrite skip \
    --max-retries 3 \
    --save-errors "$errors" \
    --simple-tui "${args[@]}"
  status=$?
  count=$(grep -c 'open\.spotify\.com' "$errors")
  [ -s "$errors" ] && [ "$count" -eq 0 ] && count=1
  if grep -q 'No results found' "$errors"; then
    fail_note="niet gevonden op YouTube Music"
  elif [ "$count" -gt 0 ]; then
    fail_note=$(tail -n 1 "$errors" | sed -E 's#^https?://[^ ]+ - ##' | cut -c1-200)
  fi
  rm -f "$errors"
  if [ "$count" -gt 0 ]; then
    failed_songs=$count
    echo "$count nummer(s) niet gelukt${fail_note:+: $fail_note}"
    return 1
  fi
  return "$status"
}
failed_songs=0
fail_note=

# The Titel/Downloaden/Converteren lines are parsed by parseYoutubeLine in
# Model.js. A " | " in a title becomes " - " because SMB shares reject "|".
#
# download_youtube [<format> [<extra yt-dlp options>...]]
download_youtube() {
  local -a args=(
    --no-playlist
    --windows-filenames
    --embed-metadata
    --replace-in-metadata title ' *\| *' ' - '
    --output '%(artist&{} - |)s%(track,title)s.%(ext)s'
    --newline
    --progress
    --progress-template 'download:Downloaden %(progress._percent_str)s'
    --print 'before_dl:Titel: %(title)s'
    --print 'post_process:%(id&Converteren|)s'
  )

  if [ "$source" = youtube-video ]; then
    args+=(-f 'bv*+ba/b' -S 'res:1080,vcodec:h264,acodec:m4a' --merge-output-format mp4)
  else
    local format=${1:-$format}
    local codec=$format
    [ "$format" = ogg ] && codec=vorbis
    args+=(-x --audio-format "$codec" --audio-quality 0)
    # Cover art in the other containers needs python-mutagen and fails the job.
    [ "$format" = mp3 ] && args+=(--embed-thumbnail)
  fi

  if [ "$source" = soundcloud ]; then
    # Go+ tracks only offer a 30 second preview; failing beats saving that.
    # Many uploads (live sets above all) have no artist, so the uploader is
    # used. Long sets come in hundreds of fragments, hence several at a time.
    args+=(
      -f 'ba[format_id!*=preview]/b[format_id!*=preview]'
      --output '%(artist,uploader&{} - |)s%(track,title)s.%(ext)s'
      --concurrent-fragments 8
    )
    # A source that is in the right codec already needs no conversion, which
    # saves minutes, quality and (for m4a) a lot of space.
    case $codec in
      mp3) args+=(-S 'acodec:mp3') ;;
      m4a) args+=(-S 'acodec:aac') ;;
    esac
    args+=("${@:2}")
  fi

  # A playlist goes on after a failed track, so the errors are collected and
  # reported at the end instead of scrolling by.
  run yt-dlp "${args[@]}" -- "$url" 2>>"$errors"
}

# yt-dlp takes one audio format per run, so a SoundCloud link gets a second run
# when the first one came across tracks that are long enough for the other
# format. That way a set with both short and long tracks comes out right too.
download_soundcloud() {
  local lengths status again=0
  if [ -z "$long_format" ] || [ "$long_format" = "$format" ]; then
    download_youtube "$format"
    return
  fi
  lengths=$(mktemp) || return 1
  download_youtube "$format" --match-filters "duration <=? $long_after" \
    --print-to-file 'pre_process:%(duration|0)s' "$lengths"
  status=$?
  if awk -v max="$long_after" '$1 + 0 > max { found = 1 } END { exit !found }' "$lengths"; then
    download_youtube "$long_format" --match-filters "duration > $long_after"
    again=$?
  fi
  rm -f "$lengths"
  [ "$status" -ne 0 ] && return "$status"
  return "$again"
}

download_ytdlp() {
  local errors status
  errors=$(mktemp) || return 1
  if [ "$source" = soundcloud ]; then
    download_soundcloud
  else
    download_youtube
  fi
  status=$?
  # Two runs report a protected track twice.
  failed_songs=$(grep '^ERROR:' "$errors" | sort -u | wc -l)
  if grep -q 'DRM protected' "$errors"; then
    fail_note="beveiligd met DRM"
  elif grep -q 'Requested format is not available' "$errors"; then
    fail_note="geen volledige versie beschikbaar"
  else
    fail_note=$(grep '^ERROR:' "$errors" | tail -n 1 | sed -E 's/^ERROR: (\[[^]]*\] )?//' | cut -c1-200)
  fi
  rm -f "$errors"
  return "$status"
}

keep_ext=
case $source in
  youtube-audio | soundcloud) keep_ext=$format ;;
  youtube-video) keep_ext=mp4 ;;
esac
long_ext=$keep_ext
[ "$source" = soundcloud ] && long_ext=${long_format:-$format}

if [ -n "$keep_ext" ] && ! command -v yt-dlp >/dev/null 2>&1; then
  echo "yt-dlp niet gevonden (installeer met: omarchy pkg add yt-dlp)"
  exit 127
fi

download() {
  if [ -n "$keep_ext" ]; then
    download_ytdlp
  else
    download_spotify
  fi
}

# retry <label> <command...>: runs the command up to $attempts times, waiting
# 2, 4, 8... seconds in between, and calls `reconnect` before each new try.
retry() {
  local label=$1 try=1 pause=2
  shift
  while :; do
    "$@" && return 0
    # Repeating a refused login gets this address blocked on many NAS systems.
    [ "$connect_state" = auth ] && return 1
    [ "$try" -ge "$attempts" ] && return 1
    echo "$label mislukt, nieuwe poging $((try + 1))/$attempts over ${pause}s"
    sleep "$pause"
    reconnect
    try=$((try + 1))
    pause=$((pause * 2))
  done
}

# report_failed <count> <where>: the closing line of a job with failed songs.
report_failed() {
  local note=${fail_note:+: $fail_note}
  if [ "$1" -gt 0 ]; then
    echo "$1 $2, $failed_songs niet gelukt$note"
  else
    echo "Niet gelukt$note"
  fi
}

reconnect() { :; }
connect_state=

make_stage() {
  local cache=${XDG_CACHE_HOME:-$HOME/.cache}/spotify-downloader
  mkdir -p "$cache" || exit 1
  stage=$(mktemp -d "$cache/job.XXXXXX") || exit 1
  trap 'rm -rf "$stage"' EXIT
  cd "$stage" || exit 1
}

# yt-dlp leaves part files, thumbnails and separate streams behind after a
# failed or cancelled run, and ffmpeg writes straight to the final name; only
# finished output may leave the staging directory.
stage_filter=(-type f -size +0c ! -name '.*' ! -name '*.part' ! -name '*.ytdl' ! -name '*.temp.*' ! -name '*.f[0-9]*.*')
[ -n "$keep_ext" ] && stage_filter+=("(" -name "*.$keep_ext" -o -name "*.$long_ext" ")")

case $dest in
  smb://*) ;;
  *)
    mkdir -p "$dest" && cd "$dest" || { echo "Kan map niet openen: $dest"; exit 1; }
    dest=$PWD
    if [ -z "$keep_ext" ]; then
      download
      exit $?
    fi

    make_stage
    download
    status=$?
    saved=0
    while IFS= read -r -d '' file; do
      if [ -e "$dest/${file##*/}" ] || mv -- "$file" "$dest/"; then
        saved=$((saved + 1))
      fi
    done < <(find "$stage" "${stage_filter[@]}" -print0)
    if [ "$status" -eq 0 ] && [ "$saved" -eq 0 ]; then
      echo "Geen bestanden gedownload"
      exit 1
    fi
    [ "$failed_songs" -gt 0 ] && report_failed "$saved" "opgeslagen"
    exit "$status"
    ;;
esac

dest=${dest%/}
# smb://[user@]host[:port]/share and the folder path below it.
share=$(printf '%s' "$dest" | sed -E 's#^(smb://[^/]+/[^/]+).*#\1#')
sub=${dest#"$share"}

# smb-share.py reuses an existing mount or mounts with the saved password, and
# reports under which uri (with or without a user) the share is mounted.
connect() {
  local uri message
  IFS=$'\t' read -r connect_state uri message < <(/usr/bin/python3 "$here/smb-share.py" connect "$share")
  if [ "$connect_state" != connected ]; then
    echo "${message:-Kan $share niet koppelen}"
    return 1
  fi
  dest=$uri$sub
  gio info "$dest" >/dev/null 2>&1 || gio mkdir -p "$dest" 2>/dev/null || gio info "$dest" >/dev/null 2>&1
}

if ! retry "Verbinden met server" connect; then
  case $connect_state in
    auth) exit 77 ;;
    unreachable) exit 69 ;;
  esac
  echo "Kan map op server niet openen: $dest"
  exit 1
fi

# From here on a failed copy re-checks the connection before trying again.
reconnect() { connect >/dev/null 2>&1; }

make_stage

# Empty stand-ins for what is on the share already, so spotdl skips those songs
# instead of downloading them again. stage_filter ignores empty files.
known=0
if [ -z "$keep_ext" ]; then
  while IFS= read -r name; do
    case $name in
      */* | .*) continue ;;
      *."$format") : >"$name" && known=$((known + 1)) ;;
    esac
  done < <(gio list "$dest" 2>/dev/null)
fi

download
status=$?

existing=$(gio list "$dest" 2>/dev/null)
copied=0
skipped=0
failed=0

# Copies under a temporary name first: a copy cut off halfway would otherwise
# count as "already on the share" from then on.
copy_file() {
  partial=$dest/.spotdl-$$.part
  if run gio copy "$1" "$partial" 2>/dev/null && gio rename "$partial" "${1##*/}" >/dev/null 2>&1; then
    partial=
    return 0
  fi
  gio remove -f "$partial" 2>/dev/null
  partial=
  return 1
}

while IFS= read -r -d '' file; do
  name=${file##*/}
  if printf '%s\n' "$existing" | grep -Fxq -- "$name"; then
    skipped=$((skipped + 1))
    continue
  fi
  echo "Kopiëren naar server: $name"
  if retry "Kopiëren" copy_file "$file"; then
    copied=$((copied + 1))
  else
    echo "Kopiëren mislukt: $name"
    failed=$((failed + 1))
  fi
done < <(find "$stage" "${stage_filter[@]}" -print0)

if [ "$failed" -gt 0 ]; then
  echo "Opslaan op server mislukt voor $failed bestand(en)"
  exit 1
fi

if [ "$failed_songs" -gt 0 ]; then
  report_failed "$((copied + skipped))" "op server"
  exit 1
fi

if [ "$copied" -eq 0 ] && [ "$skipped" -eq 0 ]; then
  if [ "$status" -eq 0 ] && [ "$known" -gt 0 ]; then
    echo "Opgeslagen op server: alles stond er al"
    exit 0
  fi
  echo "Geen bestanden gedownload"
  exit 1
fi

echo "Opgeslagen op server: $copied nieuw"
exit "$status"
