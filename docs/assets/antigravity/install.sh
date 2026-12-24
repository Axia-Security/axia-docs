#!/bin/sh
# Axia prompt capture for Google Antigravity: install, repair or remove (macOS, Linux).
#
# Push it with your device-management tool as root: it installs for every user on the machine.
# Run it again any time, or on a schedule: it only repairs what is missing or changed.
# Run it as a normal user to try it on your own account only.
#
# Fill in the two values from the Antigravity connection on the Axia Connect page.
WEBHOOK_URL='https://<your-axia-host>/api/v1/webhooks/antigravity'
WEBHOOK_SECRET='<webhook-secret>'
# install (also repairs) or uninstall. Running with --uninstall does the same as uninstall here.
ACTION=install

# ---- nothing to edit below this line ----
set -u
# System tools only, whatever the caller's PATH holds. The caller's own python3 is looked up
# further down, and only when installing for that one account.
CALLER_PATH=${PATH:-}
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
LC_ALL=C
export LC_ALL
umask 022
cd / || exit 1
# Seconds one user's step may take before the run goes on without it.
STEP_LIMIT=30
say() { printf '%s\n' "$*"; } # not echo: some shells expand a backslash in a name (DOMAIN\user)

# Device-management tools pass words of their own (Jamf: mount point, computer, user), and those
# are ignored. Anything that looks like an option is not: -Uninstall, taken for nothing, installs.
for arg in "$@"; do
  case $arg in
    --uninstall) ACTION=uninstall ;;
    -*) say "Unknown option $arg (the only option is --uninstall)." >&2; exit 2 ;;
  esac
done
case $ACTION in
  install | uninstall) ;;
  *) echo "ACTION must be install or uninstall." >&2; exit 2 ;;
esac

OS=$(uname -s)
if [ "$(id -u)" -eq 0 ]; then
  MACHINE=1
  DIR=/opt/axia/antigravity-hook
else
  MACHINE=0
  DIR=${HOME:?HOME is not set}/.axia/antigravity-hook
fi
HOOK=$DIR/axia_antigravity_hook.py
CONFIG=$DIR/config.json

printable() { # true when $1 is printable ASCII with no space (wc also counts a trailing newline)
  [ -n "$1" ] && [ "$(printf '%s' "$1" | tr -d '!-~' | wc -c | tr -d ' ')" = 0 ]
}
json_string() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

if [ "$ACTION" = install ]; then
  case "$WEBHOOK_URL$WEBHOOK_SECRET" in
    *"<your-axia-host>"* | *"<webhook-secret>"*)
      echo "Set WEBHOOK_URL and WEBHOOK_SECRET at the top of this script first." >&2
      exit 1
      ;;
  esac
  # Anything else (a pasted line break, a space, a curly quote) would leave a hook that sends nothing.
  if ! printable "$WEBHOOK_URL" || ! printable "$WEBHOOK_SECRET"; then
    echo "WEBHOOK_URL and WEBHOOK_SECRET must be plain ASCII with no spaces or line breaks: copy them again." >&2
    exit 1
  fi
  case $WEBHOOK_URL in
    http://* | https://*) ;;
    *) echo "WEBHOOK_URL must start with https:// (http:// is accepted, for a test listener)." >&2; exit 1 ;;
  esac
fi

# The first line only: ls prints a line break in a name as it is, and the rest would read as more.
owner() { ls -ldn "$1" 2>/dev/null | awk 'NR == 1 {print $3}'; }
leftovers() { # $@ = what find does with what a run that was killed left behind
  # With find, not a shell pattern: zsh stops a command whose pattern matches nothing. A user's
  # folder may be a link (a dotfiles setup) and is looked into; as root a link is never followed.
  if [ "$MACHINE" = 1 ]; then
    find "$DIR" -name '*.axia-tmp.*' ! -type d "$@" 2>/dev/null
  else
    find -H "$DIR" -name '*.axia-tmp.*' ! -type d "$@" 2>/dev/null
  fi
}
put() { # $1 = file, $2 = mode, content on stdin. The file is replaced, in one step, only when it differs:
  # a scheduled run must never leave a half-written hook under a running event.
  if [ -d "$1" ]; then
    say "$1 is a folder: remove it and run again." >&2
    return 1
  fi
  tmp=$1.axia-tmp.$$
  rm -f "$tmp"
  # set -C: a new file or nothing, never a write through something already at that name.
  if ! (set -C && cat >"$tmp") || ! chmod "$2" "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  # As root, a file someone else put there first is replaced even when it reads the same: it
  # would stay theirs to change.
  if [ -f "$1" ] && [ ! -L "$1" ] && cmp -s "$tmp" "$1" && { [ "$MACHINE" = 0 ] || [ "$(owner "$1")" = 0 ]; }; then
    rm -f "$tmp"
    chmod "$2" "$1"
  else
    mv -f "$tmp" "$1"
  fi
}

if [ "$ACTION" = install ]; then
  if [ "$MACHINE" = 1 ]; then
    for d in /opt/axia "$DIR"; do
      if [ -L "$d" ]; then
        say "$d is a symbolic link: not installing." >&2
        exit 1
      fi
    done
    # Root-owned: every user's hook reads the script and its config, none can change them.
    mkdir -p "$DIR" && chown 0:0 /opt/axia "$DIR" && chmod 755 /opt/axia "$DIR" || exit 1
    CONFIG_MODE=644
  else
    mkdir -p "$DIR" && chmod 700 "$DIR" || exit 1
    CONFIG_MODE=600
  fi
  leftovers -exec rm -f {} +
  put "$HOOK" 644 <<'AXIA_HOOK_SCRIPT' || exit 1
#!/usr/bin/env python3
"""Axia prompt capture for Google Antigravity.

Antigravity runs this on PreInvocation, PostInvocation and Stop with the event as JSON on stdin.
Each prompt the user typed is posted once to the Axia webhook, in the envelope the Claude Code and
Cursor hooks send. It never blocks or changes the agent: any failure exits 0 with empty stdout.

Why "send when the text changes" and not "send at the start of a turn": `lastUserInput` is the only
prompt field, and Antigravity repeats the previous prompt when it wakes the agent by itself (a
background command finished, an agent message arrived), and shows a queued prompt only after the
model call for it has started. Known cost: the same text typed twice in a row is sent once.

The webhook URL and secret come from config.json next to this script, not from AXIA_WEBHOOK_URL /
AXIA_WEBHOOK_SECRET: on a machine that also runs the Cursor or Claude Code hook those variables
hold another connection's URL and secret.

Run it as `python3 -I <this file>` (`py -3 -I` on Windows), as the installers do: without -I a file
named like a standard module in the working directory or on PYTHONPATH is imported instead.
"""

import datetime as dt
import errno
import getpass
import hashlib
import json
import os
import shutil
import subprocess as sp
import sys
import time
from typing import IO, Optional, Tuple

if sys.platform == "win32":
    import msvcrt
else:
    import fcntl

CONFIG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "config.json")
STATE = os.path.join(os.path.expanduser("~"), ".axia", "antigravity-hook", "sent.json")
KEEP = 200  # conversations remembered
# Antigravity kills the hook after HOOK_LIFE: the identity lookup (TOOLS_WAIT + GIT_WAIT at most)
# and then the wait for the lock must fit in that with room to spare.
HOOK_LIFE = 10.0
TOOLS_WAIT = 1.0
GIT_WAIT = 2.0
LOCK_WAIT = 5.0
LOCK_BUSY = (errno.EAGAIN, errno.EACCES, errno.EWOULDBLOCK)
# Windows process flags (0 elsewhere, where Python refuses any other value): no console window for
# a helper program; DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP for the child that posts, which
# has no fork there. On macOS and Linux the child gets a session of its own instead.
NO_WINDOW = 0x08000000 if sys.platform == "win32" else 0
DETACHED = 0x00000208 if sys.platform == "win32" else 0

POST = (
    "import os,sys,json,urllib.request as r;"
    "r.urlopen(r.Request(sys.argv[1],data=sys.stdin.buffer.read(),"
    "headers=json.loads(os.environ[sys.argv[2]])),timeout=5)"
)


def clean(value: object) -> str:
    """The value as text that strict UTF-8 can carry; anything that is not text becomes ''."""
    if not isinstance(value, str):
        return ""
    # A lone surrogate (JSON allows "\ud800") cannot be hashed, and enrichment refuses it too.
    return value.encode("utf-8", "replace").decode("utf-8")


def lock(f: IO[bytes]) -> None:
    """Take the state file's lock, waiting LOCK_WAIT at most (OSError when the wait runs out)."""
    deadline = time.monotonic() + LOCK_WAIT
    while True:
        try:
            if sys.platform == "win32":
                f.seek(0)
                msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return
        except OSError as e:
            # Wait only for another run. Where locks do not work at all (some network homes)
            # waiting would cost every event the full LOCK_WAIT.
            if e.errno not in LOCK_BUSY or time.monotonic() >= deadline:
                raise
            time.sleep(0.05)


def unlock(f: IO[bytes]) -> None:
    # Closing the file drops the lock, but Windows may take a while to do it.
    if sys.platform == "win32":
        try:
            f.seek(0)
            msvcrt.locking(f.fileno(), msvcrt.LK_UNLCK, 1)
        except OSError:
            pass


def now() -> int:
    """The time in whole microseconds: as text it keeps its length until the year 2286, and two
    steps of one run never share a value, as they could in milliseconds."""
    return int(time.time() * 1000000)


def parse(data: bytes) -> dict:
    """The remembered conversations from the file: {id: [digest of the last text sent, time, digest
    of the text sent before it, time]}."""
    try:
        sent = json.loads(data.decode("utf-8"))
    except (ValueError, RecursionError):
        return {}
    if not isinstance(sent, dict):
        return {}

    def number(value: object) -> bool:
        return isinstance(value, (int, float)) and not isinstance(value, bool)

    return {
        k: v
        for k, v in sent.items()
        if isinstance(v, list)
        and len(v) == 4
        and isinstance(v[0], str)
        and number(v[1])
        and isinstance(v[2], str)
        and number(v[3])
    }


def save(f: IO[bytes], text: str) -> None:
    # Over the old bytes, then cut the rest: the file never passes through "empty".
    data = text.encode("ascii")
    f.seek(0)
    if f.write(data) != len(data):
        # A full disk gives a short write, not an error.
        raise OSError(errno.ENOSPC, "short write")
    f.truncate()


def output(command: list, wait: float) -> Tuple[bytes, Optional[int]]:
    """(stdout, exit code) of a helper program; (b"", None) when it does not end in time."""
    try:
        p = sp.Popen(
            command, stdin=sp.DEVNULL, stdout=sp.PIPE, stderr=sp.DEVNULL, creationflags=NO_WINDOW
        )
    except OSError:
        return b"", None
    try:
        return p.communicate(timeout=wait)[0], p.returncode
    except sp.TimeoutExpired:
        # Not subprocess.run: after the kill it reads the pipe again with no limit, and a
        # grandchild that still holds the pipe (git.exe is a wrapper) would hang the hook.
        p.kill()
        return b"", None


def git_email() -> str:
    git = shutil.which("git")
    # A relative result comes from the working directory or a relative PATH entry: a repository
    # can carry a file named git there.
    if not git or not os.path.isabs(git):
        return ""
    if sys.platform == "darwin" and os.path.realpath(git) == "/usr/bin/git":
        # Without the developer tools this file is a stub that opens an install dialog.
        if output(["/usr/bin/xcode-select", "-p"], TOOLS_WAIT)[1] != 0:
            return ""
    email, code = output([git, "config", "user.email"], GIT_WAIT)
    # A git that fails may still print: a wrapper's complaint is not a name.
    return email.decode("utf-8", "replace").strip() if code == 0 else ""


def user() -> str:
    name = os.environ.get("AXIA_USER_EMAIL") or git_email()
    if not name:
        try:
            name = getpass.getuser()
        except Exception:
            name = ""
    return clean(name)


def send(url: str, secret: str, body: bytes) -> None:
    """Hand the body to a detached child that posts it; returns once it is all in the pipe."""
    headers = json.dumps({"Content-Type": "application/json", "X-Webhook-Secret": secret})
    child = sp.Popen(
        [sys.executable, "-I", "-c", POST, url, "AXIA_HOOK_HEADERS"],
        stdin=sp.PIPE,
        stdout=sp.DEVNULL,
        stderr=sp.DEVNULL,
        env=dict(os.environ, AXIA_HOOK_HEADERS=headers),
        creationflags=DETACHED,
        start_new_session=True,
    )
    if child.stdin:
        child.stdin.write(body)
        child.stdin.close()


def envelope(event: dict, text: str, conversation: str, root: str, who: str) -> bytes:
    paths = event.get("workspacePaths")
    first = paths[0] if isinstance(paths, list) and paths else ""
    return json.dumps(
        {
            "event": "user_prompt_submit",
            "timestamp": dt.datetime.now(dt.timezone.utc).isoformat(),
            "project_dir": clean(event.get("cwd")) or clean(first),
            "data": {
                "user_prompt": text,
                "session_id": root,
                "prompt_id": f"{conversation}:{now() // 1000}",
                "user": who,
            },
        }
    ).encode("utf-8")


def main() -> None:
    started = now()
    with open(CONFIG, encoding="utf-8-sig") as config_file:
        config = json.load(config_file)
    url, secret = config["webhook_url"], config["webhook_secret"]
    event = json.load(sys.stdin.buffer)
    text = clean(event.get("lastUserInput"))
    if not text:
        return
    conversation = clean(event.get("conversationId"))
    root = clean(event.get("rootConversationId")) or conversation
    digest = hashlib.sha256(text.encode("utf-8")).hexdigest()

    # Most events repeat a prompt already sent: leave before the identity lookup and the lock.
    try:
        with open(STATE, "rb") as peek:
            if parse(peek.read()).get(root, [None])[0] == digest:
                return
    except OSError:
        pass
    # The lookup can take seconds (git), so it runs before the lock, not under it.
    who = user()

    def post() -> None:
        send(url, secret, envelope(event, text, conversation, root, who))

    # Without a usable memory, one send per turn start is the closest to once per prompt.
    turn_start = event.get("hookEventName") == "PreInvocation" and event.get("invocationNum") == 0
    f: Optional[IO[bytes]] = None
    try:
        os.makedirs(os.path.dirname(STATE), exist_ok=True)
        f = os.fdopen(os.open(STATE, os.O_RDWR | os.O_CREAT, 0o600), "r+b", buffering=0)
        lock(f)
    except OSError:
        if f:
            f.close()
        if turn_start:
            post()
        return
    # One lock around compare, send and record: PostInvocation and Stop arrive milliseconds
    # apart and must not both find the prompt unsent.
    try:
        sent = parse(f.read())
        last = sent.get(root, ["", 0, "", 0])
        if last[0] == digest:
            return
        # This run was still looking the identity up while another run sent this text and the
        # next turn sent a newer one: it is late, and sending now would repeat both. Only a text
        # whose hand-over ended after this run began counts, and no run lives longer than
        # HOOK_LIFE, so a prompt typed again later is still sent.
        if last[2] == digest and 0 <= last[3] - started <= HOOK_LIFE * 1000000:
            return
        before = json.dumps(sent)
        sent[root] = [digest, now(), last[0], last[1]]
        others = sorted((k for k in sent if k != root), key=lambda k: sent[k][1])
        for old in others[: max(len(sent) - KEEP, 0)]:
            del sent[old]
        after = json.dumps(sent)
        try:
            # Prove the file takes a write of the size the record needs before sending: a file
            # that opens but cannot be written would send the prompt again on every event.
            save(f, before.ljust(len(after)))
        except OSError:
            if turn_start:
                post()
            return
        post()
        # The time of the record is the end of the hand-over, which takes a while for a long
        # prompt: a run that began during it did not see this text recorded and is late too.
        sent[root][1] = now()
        try:
            save(f, json.dumps(sent))
        except OSError:
            pass  # the prompt is handed over: this run must not send it again
    finally:
        unlock(f)
        f.close()


if __name__ == "__main__":
    sys.excepthook = lambda *a: os._exit(0)
    main()
AXIA_HOOK_SCRIPT
  printf '{"webhook_url": "%s", "webhook_secret": "%s"}\n' \
    "$(json_string "$WEBHOOK_URL")" "$(json_string "$WEBHOOK_SECRET")" | put "$CONFIG" "$CONFIG_MODE" || exit 1
fi

# Root never runs Python: an interpreter or a module a user can write would run as root.
# Each user's hooks.json is edited by a Python started as that user.
if [ "$MACHINE" = 0 ]; then
  RUN_AS=self
elif command -v runuser >/dev/null 2>&1; then
  RUN_AS=runuser
elif command -v sudo >/dev/null 2>&1; then
  RUN_AS=sudo
else
  RUN_AS=none
fi
as_user() { # $1 = user, then the command. Its input is file descriptor 3; it prints nothing.
  # Given STEP_LIMIT seconds: a user can stop their own processes, or own an interpreter that
  # never answers, and the users after them must still get their turn. The exit code is the
  # command's, or 137 when it was cut off.
  as_user_name=$1
  shift
  case $RUN_AS in
    self) env -i PATH="$PATH" "$@" <&3 3<&- >/dev/null 2>&1 & ;;
    runuser) runuser -u "$as_user_name" -- env -i PATH="$PATH" "$@" <&3 3<&- >/dev/null 2>&1 & ;;
    sudo) sudo -n -H -u "$as_user_name" -- env -i PATH="$PATH" "$@" <&3 3<&- >/dev/null 2>&1 & ;;
    *) return 127 ;;
  esac
  step=$!
  (
    trap 'kill "$nap" 2>/dev/null; exit 0' TERM
    sleep "$STEP_LIMIT" &
    nap=$!
    wait "$nap"
    kill -KILL "$step" 2>/dev/null
  ) 3<&- >/dev/null 2>&1 &
  guard=$!
  wait "$step"
  step_code=$?
  kill "$guard" 2>/dev/null
  wait "$guard" 2>/dev/null
  return "$step_code"
}

changed_by_others() { # $1 = mode as ls prints it, $2 = group id: someone besides the owner can write
  case $1 in
    l*) return 1 ;; # a link's own mode means nothing; its owner and its folder are what count
    ????????w*) return 0 ;;
    ?????w*) # group-writable: fine for root's group, and on a Mac for admin (80), who can be root anyway
      [ "$2" != 0 ] && { [ "$OS" != Darwin ] || [ "$2" != 80 ]; }
      ;;
    *) return 1 ;;
  esac
}
only_theirs() { # $1 = path (a link is not followed), $2 = uid: only root and that user can change it
  # In ( ): ksh and zsh run the last part of a pipe in the shell itself, where exit ends the run.
  ls -ldn "$1" 2>/dev/null | (
    read -r mode _ uid gid _ || exit 1
    case $uid in
      0 | "$2") ;;
      *) exit 1 ;;
    esac
    ! changed_by_others "$mode" "$gid"
  )
}
trusted_for() { # $1 = interpreter path, $2 = uid: the file, every folder and every link on the way
  # to it can be changed only by root or by that user. Anyone else who could change one of them
  # would run code as this user. The way is walked from / one name at a time, and a link is
  # checked where it sits before it is followed.
  todo=$1
  at=
  hops=0
  while [ -n "$todo" ]; do
    case $todo in
      /*)
        only_theirs / "$2" || return 1
        at=/
        todo=${todo#/}
        continue
        ;;
    esac
    [ -n "$at" ] || return 1
    name=${todo%%/*}
    case $todo in
      */*) todo=${todo#*/} ;;
      *) todo= ;;
    esac
    case $name in
      "" | .) continue ;;
      ..)
        at=$(dirname -- "$at")
        continue
        ;;
    esac
    next=${at%/}/$name
    only_theirs "$next" "$2" || return 1
    if [ -L "$next" ]; then
      hops=$((hops + 1))
      [ "$hops" -le 20 ] || return 1
      target=$(readlink "$next") || return 1
      todo=$target${todo:+/$todo}
    else
      at=$next
    fi
  done
  [ -f "$at" ]
}

# 42, not 0: 0 is also what a stand-in that never ran the check returns. A virtual environment is
# refused: it is deleted with its project, and the command would then fail on every event.
PROBE='import sys; sys.exit(42 if sys.version_info >= (3, 6) and sys.prefix == sys.base_prefix else 1)'
python_for() { # $1 = user, $2 = uid: prints the Python 3 to use for that user
  if [ "$MACHINE" = 1 ]; then
    set -- "$1" "$2" /usr/bin/python3 /usr/local/bin/python3 /opt/homebrew/bin/python3
  else
    set -- "$1" "$2" "$(PATH=$CALLER_PATH command -v python3 2>/dev/null)" \
      /usr/bin/python3 /opt/homebrew/bin/python3 /usr/local/bin/python3
  fi
  python_user=$1
  python_uid=$2
  shift 2
  for candidate in "$@"; do
    case $candidate in
      /*) ;;
      *) continue ;;
    esac
    # On a Mac without the developer tools this file is a stub that opens an install dialog.
    if [ "$candidate" = /usr/bin/python3 ] && [ "$OS" = Darwin ] && ! xcode-select -p >/dev/null 2>&1; then
      continue
    fi
    if [ "$MACHINE" = 1 ] && ! trusted_for "$candidate" "$python_uid"; then
      continue
    fi
    # Run it once as the user: a broken interpreter must not hide a working one further down.
    as_user "$python_user" "$candidate" -I -c "$PROBE" 3</dev/null
    if [ $? = 42 ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

home_of() { # $1 = user: the account's home folder as the system lists it, or nothing
  if [ "$OS" = Darwin ]; then
    dscl . -read "/Users/$1" NFSHomeDirectory 2>/dev/null | sed -n 's/^NFSHomeDirectory: //p'
  elif command -v getent >/dev/null 2>&1; then
    getent passwd "$1" | awk -F: '{print $6; exit}'
  fi
}
entry_state() { # $1 = user, $2 = home ("" = look it up). Is our entry in the user's hooks.json?
  # 0 = yes, 1 = no, 2 = cannot tell. Read as the user, without Python.
  entry_home=${2:-$(home_of "$1")}
  [ -n "$entry_home" ] || return 2
  # Codes of its own: runuser and sudo answer 1 for their own failures, as grep does for "no".
  as_user "$1" /bin/sh -c '[ -e "$1" ] || exit 41; grep -qF "\"axia-prompt-capture\"" "$1"
    case $? in 0) exit 40 ;; 1) exit 41 ;; *) exit 42 ;; esac' sh "$entry_home/.gemini/config/hooks.json" 3</dev/null
  case $? in
    40) return 0 ;;
    41) return 1 ;;
    *) return 2 ;;
  esac
}

HANDLED=0
FAILED=0
edit_hooks() { # $1 = user, $2 = uid, $3 = home folder ("" = the account's own)
  if [ "$RUN_AS" = none ]; then
    say "$1: SKIPPED, neither runuser nor sudo is available to act as the user"
    FAILED=1
    return
  fi
  python=$(python_for "$1" "$2")
  if [ -z "$python" ]; then
    entry_state "$1" "$3"
    entry=$?
    if [ "$entry" = 0 ]; then
      say "$1: SKIPPED, no usable Python 3 (3.6 or later) for this user; an entry from an earlier run is still in its hooks.json"
      FAILED=1
    elif [ "$entry" = 1 ] && [ "$ACTION" = uninstall ]; then
      say "$1: no change" # nothing of ours to remove, so no Python is needed
      HANDLED=$((HANDLED + 1))
    else
      say "$1: SKIPPED, no usable Python 3 (3.6 or later) for this user"
      FAILED=1
    fi
    return
  fi
  as_user "$1" "$python" -I - "$ACTION" "$MACHINE" "$3" "$python" "$HOOK" 3<<'AXIA_HOOKS_EDITOR'
import json
import os
import pwd
import shlex
import stat
import sys

action, machine, home, python, script = sys.argv[1:6]
if machine == "1" and os.getuid() == 0:
    sys.exit(30)
home = home or pwd.getpwuid(os.getuid()).pw_dir
if not os.path.isdir(home):
    sys.exit(20)
# A service account whose home is not its own to write (and which never ran Antigravity) is not
# a failure to report on every run.
if (
    action == "install"
    and not os.path.lexists(os.path.join(home, ".gemini"))
    and not os.access(home, os.W_OK)
):
    sys.exit(23)

NAME = "axia-prompt-capture"
command = shlex.quote(python) + " -I " + shlex.quote(script)
entry = [{"type": "command", "command": command, "timeout": 10}]
ours = {"PreInvocation": entry, "PostInvocation": entry, "Stop": entry}
link = os.path.join(home, ".gemini", "config", "hooks.json")
# A hooks.json that is a symbolic link (a dotfiles folder) is written through to its target.
path = os.path.realpath(link)
tmp = path + ".axia-tmp"

try:
    os.remove(tmp)  # left by a run that was killed
except OSError:
    pass  # none there, or one that stays: it holds no secret, and a write will report it

try:
    hooks = {}
    mode = 0o644
    if os.path.lexists(path):
        found = os.stat(path)
        if not stat.S_ISREG(found.st_mode):
            sys.exit(22)  # opening a FIFO would wait for a writer
        mode = stat.S_IMODE(found.st_mode)
        with open(path, encoding="utf-8-sig") as f:
            text = f.read()
        if text.strip():
            hooks = json.loads(text)
            if not isinstance(hooks, dict):
                sys.exit(21)
    before = json.dumps(hooks, sort_keys=True)
    if action == "install":
        hooks[NAME] = ours
    else:
        hooks.pop(NAME, None)
    changed = json.dumps(hooks, sort_keys=True) != before
    if changed and action == "uninstall" and not hooks and not os.path.islink(link):
        os.remove(path)
    elif changed:
        try:
            data = (json.dumps(hooks, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
        except UnicodeEncodeError:
            data = (json.dumps(hooks, indent=2) + "\n").encode("ascii")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        try:
            with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as f:
                f.write(data)
            os.chmod(tmp, mode)
            os.replace(tmp, path)
        except OSError:
            if os.path.lexists(tmp):
                os.remove(tmp)
            raise
except ValueError:
    sys.exit(21)
except OSError:
    sys.exit(22)

if action == "uninstall":
    state = os.path.join(home, ".axia", "antigravity-hook")
    try:
        os.remove(os.path.join(state, "sent.json"))
    except OSError:
        pass
    if machine == "1":
        for folder in (state, os.path.dirname(state)):
            try:
                os.rmdir(folder)
            except OSError:
                pass
sys.exit((11 if action == "install" else 12) if changed else 10)
AXIA_HOOKS_EDITOR
  # 0 is not a success: it is what a Python that never ran the editor returns.
  case $? in
    10) say "$1: no change"; HANDLED=$((HANDLED + 1)) ;;
    11) say "$1: installed"; HANDLED=$((HANDLED + 1)) ;;
    12) say "$1: removed"; HANDLED=$((HANDLED + 1)) ;;
    20) say "$1: skipped, no home folder" ;;
    23) say "$1: skipped, the account cannot write its home folder" ;;
    21) say "$1: SKIPPED, ~/.gemini/config/hooks.json is not valid JSON; left as it is"; FAILED=1 ;;
    22) say "$1: SKIPPED, ~/.gemini/config/hooks.json could not be read or written; left as it is"; FAILED=1 ;;
    137) say "$1: FAILED, no answer within $STEP_LIMIT seconds"; FAILED=1 ;;
    *) say "$1: FAILED, editing ~/.gemini/config/hooks.json ended with an error"; FAILED=1 ;;
  esac
}

if [ "$MACHINE" = 1 ]; then
  # Accounts by their home folder, plus the ones the system lists (a home can be elsewhere).
  uids=$(
    {
      for home in /Users/* /home/*; do
        [ -d "$home" ] && [ ! -L "$home" ] || continue
        owner "$home"
        # A domain's homes sit one level down (/home/DOMAIN/user), in a folder only root can
        # change. In one that everyone can write (/Users/Shared) any user decides what is found.
        only_theirs "$home" 0 || continue
        for inner in "$home"/*; do
          [ -d "$inner" ] && [ ! -L "$inner" ] && owner "$inner"
        done
      done
      if [ "$OS" = Darwin ]; then
        dscl . -list /Users UniqueID 2>/dev/null | awk '$NF >= 500 {print $NF}'
      elif command -v getent >/dev/null 2>&1; then
        getent passwd | awk -F: '$3 >= 1000 && $3 != 65534 {print $3}'
      fi
    } | sort -un
  )
  for uid in $uids; do
    [ "$uid" -gt 0 ] 2>/dev/null || continue # also drops what is not a number
    # The name must lead back to the same number: a number past 32 bits is read as another
    # account on a Mac (2^32 as root).
    if user=$(id -un "$uid" 2>/dev/null) && [ -n "$user" ] && [ "$(id -u "$user" 2>/dev/null)" = "$uid" ]; then
      edit_hooks "$user" "$uid" ""
    else
      say "uid $uid: skipped, no such account"
    fi
  done
else
  edit_hooks "$(id -un)" "$(id -u)" "$HOME"
fi
if [ "$HANDLED" = 0 ]; then
  echo "No user account was handled." >&2
  FAILED=1
fi

if [ "$ACTION" = uninstall ]; then
  # Without its config the hook sends nothing and exits quietly.
  rm -f "$CONFIG"
  leftovers -exec rm -f {} + # a copy of the config holds the secret too
  if [ "$FAILED" = 0 ]; then
    rm -f "$HOOK"
    rmdir "$DIR" 2>/dev/null && rmdir "$(dirname "$DIR")" 2>/dev/null
  else
    # An entry may still point at the script: without it every event would end in an error.
    say "The hook script was kept in $DIR because not every hooks.json could be edited. Fix what is listed above and run the uninstall again." >&2
  fi
  if [ -e "$CONFIG" ] || [ -n "$(leftovers -print)" ]; then
    say "The config could not be removed: the Webhook Secret is still in $DIR." >&2
    FAILED=1
  fi
fi
exit "$FAILED"
