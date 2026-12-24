# Axia prompt capture for Google Antigravity: install, repair or remove (Windows).
#
# Run it as the user who uses Antigravity, never as SYSTEM: push it with your device-management
# tool in the user context (Intune: "Run this script using the logged on credentials: Yes").
# It handles the account that runs it, and nothing else on the machine. Run it again any time, or
# on a schedule: it only repairs what is missing or changed.
# Runs on Windows PowerShell 5.1 (powershell.exe), which every Windows 10 and 11 has.
param([switch]$Uninstall)

# Fill in the two values from the Antigravity connection on the Axia Connect page.
$WebhookUrl = 'https://<your-axia-host>/api/v1/webhooks/antigravity'
$WebhookSecret = '<webhook-secret>'
# install (also repairs) or uninstall. Running with -Uninstall does the same as uninstall here.
$Action = 'install'

# ---- nothing to edit below this line ----
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

if ($args.Count -gt 0) {
    Write-Output ('Unknown argument ' + $args[0] + ' (the only option is -Uninstall).')
    exit 2
}
if ($Uninstall) { $Action = 'uninstall' }
if ($Action -ne 'install' -and $Action -ne 'uninstall') {
    Write-Output 'Action must be install or uninstall.'
    exit 2
}
# PowerShell 7 reads and writes JSON differently (it turns date-like text into dates), so a
# user's other hooks could come back changed.
if ($PSVersionTable.PSVersion.Major -ne 5) {
    Write-Output 'Run this script with Windows PowerShell 5.1 (powershell.exe), not PowerShell 7 (pwsh.exe).'
    exit 2
}
# SYSTEM has no Antigravity of its own, and from there a write into a user's folders can be
# turned against the machine (a link the user plants is followed with SYSTEM's rights).
$Sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
if ($Sid -eq 'S-1-5-18') {
    Write-Output 'Nothing was changed: run this script as the user who uses Antigravity, not as SYSTEM. Push it in the user context (Intune: "Run this script using the logged on credentials: Yes").'
    exit 1
}

function Test-Printable([string]$Value) {
    # Printable ASCII with no space. \z, not $: $ also matches before a final line break.
    return ($Value -cmatch '^[\x21-\x7E]+\z')
}

if ($Action -eq 'install') {
    if ($WebhookUrl.Contains('<your-axia-host>') -or $WebhookSecret.Contains('<webhook-secret>')) {
        Write-Output 'Set $WebhookUrl and $WebhookSecret at the top of this script first.'
        exit 1
    }
    # Anything else (a pasted line break, a space, a curly quote) would leave a hook that sends nothing.
    if (-not (Test-Printable $WebhookUrl) -or -not (Test-Printable $WebhookSecret)) {
        Write-Output '$WebhookUrl and $WebhookSecret must be plain ASCII with no spaces or line breaks: copy them again.'
        exit 1
    }
    if ($WebhookUrl -notmatch '^https?://') {
        Write-Output '$WebhookUrl must start with https:// (http:// is accepted, for a test listener).'
        exit 1
    }
}

$HookName = 'axia-prompt-capture'
$Events = @('PreInvocation', 'PostInvocation', 'Stop')
$Label = [System.Environment]::UserName
if ([string]::IsNullOrEmpty($env:USERPROFILE)) {
    Write-Output 'Nothing was changed: this account has no profile folder (USERPROFILE is not set).'
    exit 1
}
$Dir = Join-Path (Join-Path $env:USERPROFILE '.axia') 'antigravity-hook'
$HookPath = Join-Path $Dir 'axia_antigravity_hook.py'
$ConfigPath = Join-Path $Dir 'config.json'
$StatePath = Join-Path $Dir 'sent.json'
$HooksFolder = Join-Path (Join-Path $env:USERPROFILE '.gemini') 'config'
$HooksPath = Join-Path $HooksFolder 'hooks.json'
# Without a byte-order mark (Windows PowerShell's own UTF-8 writers add one), and refusing bytes
# that are not UTF-8 instead of replacing them silently.
$Utf8 = New-Object System.Text.UTF8Encoding($false, $true)

$HookText = @'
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
'@
$HookText = ($HookText -replace "`r`n", "`n") + "`n"

function Test-Link([string]$Path) {
    # True when the path is a symbolic link, a junction or another reparse point.
    try {
        $attributes = [System.IO.File]::GetAttributes($Path)
    } catch {
        return $false
    }
    return (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Test-SameBytes([byte[]]$Left, [byte[]]$Right) {
    return ([System.Convert]::ToBase64String($Left) -ceq [System.Convert]::ToBase64String($Right))
}

function Remove-File([string]$Path) {
    if ([System.IO.File]::Exists($Path)) { [System.IO.File]::Delete($Path) }
}

function Set-FileBytes([string]$Path, [byte[]]$Bytes) {
    # Replaces the file, in one step, only when it differs: a scheduled run must never leave a
    # half-written hook under a running event.
    $exists = [System.IO.File]::Exists($Path)
    if ($exists -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($Path)) $Bytes)) { return }
    $temp = $Path + '.axia-tmp'
    try {
        Remove-File $temp
        # CreateNew: a new file or an error, never a write through something already at that name.
        $stream = New-Object System.IO.FileStream($temp, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $stream.Write($Bytes, 0, $Bytes.Length)
        } finally {
            $stream.Dispose()
        }
        if ($exists) {
            [System.IO.File]::Replace($temp, $Path, [NullString]::Value)
        } else {
            [System.IO.File]::Move($temp, $Path)
        }
    } catch {
        $problem = $_.Exception.Message
        # Windows can fail a replace after it has removed the old file (another program held
        # it): the new one, still under its temporary name, is then the only copy. Finish by
        # hand, and if that fails too, leave that copy where it is and say where.
        if ($exists -and -not [System.IO.File]::Exists($Path) -and [System.IO.File]::Exists($temp)) {
            try {
                [System.IO.File]::Move($temp, $Path)
                return
            } catch {
                throw ($Path + ' is gone and its new content is in ' + $temp + ': ' + $problem)
            }
        }
        try { Remove-File $temp } catch { }
        throw ($Path + ': ' + $problem)
    }
}

function ConvertTo-JsonText([string]$Value) {
    return $Value.Replace('\', '\\').Replace('"', '\"')
}

function Remove-EmptyFolder([string]$Path) {
    try {
        if ([System.IO.Directory]::Exists($Path) -and
            @([System.IO.Directory]::GetFileSystemEntries($Path)).Count -eq 0) {
            [System.IO.Directory]::Delete($Path)
        }
    } catch {
    }
}

function Test-Python([string]$Launcher) {
    # Runs Python once through the launcher. 42, not 0: 0 is also what a stand-in that never ran
    # the check returns. 'Stop' would turn a line the launcher writes to stderr into an exception.
    $ErrorActionPreference = 'Continue'
    & $Launcher -3 -I -c 'import sys; sys.exit(42 if sys.version_info >= (3, 6) else 1)' 2>&1 | Out-Null
    return ($LASTEXITCODE -eq 42)
}

function Get-HookCommand([string]$Path) {
    # The command must not start with a quote: `cmd /c` strips the outer quotes of one that does.
    # The path is quoted only when it needs it, so that no quote has to survive the way from
    # Antigravity to cmd where none is needed.
    if ($Path -cmatch '^[A-Za-z0-9_.:\\-]+\z') { return ('py -3 -I ' + $Path) }
    return ('py -3 -I "' + $Path + '"')
}

function Test-OurEntry($Value, [string]$Command) {
    # True when the entry is exactly ours, whatever order its names are in.
    if ($Value -isnot [System.Management.Automation.PSCustomObject]) { return $false }
    if (@($Value.PSObject.Properties).Count -ne $Events.Count) { return $false }
    foreach ($name in $Events) {
        $found = $Value.PSObject.Properties[$name]
        if ($null -eq $found) { return $false }
        # A list, checked before @() would make one of a single step that is not in a list.
        if ($found.Value -isnot [array]) { return $false }
        $list = @($found.Value)
        if ($list.Count -ne 1 -or $list[0] -isnot [System.Management.Automation.PSCustomObject]) { return $false }
        $fields = $list[0].PSObject.Properties
        if (@($fields).Count -ne 3) { return $false }
        if ($null -eq $fields['type'] -or $fields['type'].Value -cne 'command') { return $false }
        if ($null -eq $fields['command'] -or $fields['command'].Value -cne $Command) { return $false }
        if ($null -eq $fields['timeout']) { return $false }
        $timeout = $fields['timeout'].Value
        # A number, not "10": PowerShell would call the two equal.
        if (($timeout -isnot [int] -and $timeout -isnot [long]) -or $timeout -ne 10) { return $false }
    }
    return $true
}

function Test-JsonObjectFile([string]$Path) {
    # True when the file holds one whole JSON object, as a hooks.json does.
    try {
        # Without the byte-order mark an editor may have put first.
        $text = $Utf8.GetString([System.IO.File]::ReadAllBytes($Path)).TrimStart([char]0xFEFF)
        if (-not $text.TrimStart().StartsWith('{')) { return $false }
        $null = ConvertFrom-Json -InputObject $text
        return $true
    } catch {
        return $false
    }
}

function Update-Hooks {
    # Returns one word of result; throws with the reason when hooks.json must be left alone.
    # A linked hooks.json would be replaced by a plain file, and the file it points to left as it was.
    if (Test-Link $HooksPath) { throw ($HooksPath + ' is a link; left as it is') }

    # A replace that failed halfway leaves the user's hooks under the temporary name, as their
    # only copy: put it in place and go on from it. What does not read as a whole JSON object is
    # the rest of a first write that was killed, and no copy of anything.
    $temp = $HooksPath + '.axia-tmp'
    if (-not [System.IO.File]::Exists($HooksPath) -and [System.IO.File]::Exists($temp)) {
        if (Test-JsonObjectFile $temp) {
            try {
                [System.IO.File]::Move($temp, $HooksPath)
            } catch {
                throw ($HooksPath + ' is gone and its content is in ' + $temp + ': ' + $_.Exception.Message)
            }
        } else {
            Remove-File $temp
        }
    }

    $original = $null
    $text = ''
    if ([System.IO.File]::Exists($HooksPath)) {
        $original = [System.IO.File]::ReadAllBytes($HooksPath)
        $start = 0
        if ($original.Length -ge 3 -and $original[0] -eq 0xEF -and $original[1] -eq 0xBB -and $original[2] -eq 0xBF) { $start = 3 }
        try {
            $text = $Utf8.GetString($original, $start, $original.Length - $start)
        } catch {
            throw ($HooksPath + ' is not valid JSON; left as it is')
        }
    }
    if ($text.Trim().Length -eq 0) {
        $hooks = New-Object psobject
    } else {
        # ConvertFrom-Json alone would also take a list or a bare value.
        if (-not $text.TrimStart().StartsWith('{')) { throw ($HooksPath + ' is not valid JSON; left as it is') }
        try {
            $hooks = ConvertFrom-Json -InputObject $text
        } catch {
            throw ($HooksPath + ' is not valid JSON; left as it is')
        }
        if ($null -eq $hooks -or $hooks -isnot [System.Management.Automation.PSCustomObject]) {
            throw ($HooksPath + ' is not valid JSON; left as it is')
        }
    }

    $command = Get-HookCommand $HookPath
    $current = $hooks.PSObject.Properties[$HookName]

    if ($Action -eq 'install') {
        if ($null -ne $current -and (Test-OurEntry $current.Value $command)) { return 'no change' }
        $entry = '[{"type": "command", "command": "' + (ConvertTo-JsonText $command) + '", "timeout": 10}]'
        # From JSON text, not from PowerShell arrays: a one-item array can collapse into its item.
        $ours = ConvertFrom-Json -InputObject ('{"PreInvocation": ' + $entry + ', "PostInvocation": ' + $entry + ', "Stop": ' + $entry + '}')
        Add-Member -InputObject $hooks -MemberType NoteProperty -Name $HookName -Value $ours -Force
        $result = 'installed'
    } else {
        if ($null -eq $current) { return 'no change' }
        $hooks.PSObject.Properties.Remove($HookName)
        $result = 'removed'
        if (@($hooks.PSObject.Properties).Count -eq 0) {
            [System.IO.File]::Delete($HooksPath)
            return $result
        }
    }

    # Depth: the default of 2 would flatten everything below the second level.
    $newText = (ConvertTo-Json -InputObject $hooks -Depth 100) + "`n"
    [System.IO.Directory]::CreateDirectory($HooksFolder) | Out-Null
    Set-FileBytes $HooksPath ($Utf8.GetBytes($newText))

    # Read it back: if the file does not hold exactly what was meant, put the user's file back.
    $verified = $false
    try {
        $back = ConvertFrom-Json -InputObject ($Utf8.GetString([System.IO.File]::ReadAllBytes($HooksPath)))
        $verified = ((ConvertTo-Json -InputObject $back -Depth 100 -Compress) -ceq (ConvertTo-Json -InputObject $hooks -Depth 100 -Compress))
        if ($verified -and $Action -eq 'install') {
            $verified = (Test-OurEntry $back.PSObject.Properties[$HookName].Value $command)
        }
    } catch {
        $verified = $false
    }
    if (-not $verified) {
        if ($null -ne $original) {
            Set-FileBytes $HooksPath $original
        } else {
            Remove-File $HooksPath
        }
        throw ($HooksPath + ' did not read back as written; the original was put back')
    }
    return $result
}

# ---- the script and its config ----
if ($Action -eq 'install') {
    $launcher = Get-Command -Name 'py.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $launcher -or -not (Test-Python $launcher.Source)) {
        Write-Output ($Label + ': SKIPPED, no usable Python 3 (3.6 or later): install Python 3 from python.org (it brings the py launcher), then run this again')
        exit 1
    }
    try {
        [System.IO.Directory]::CreateDirectory($Dir) | Out-Null
        Set-FileBytes $HookPath ($Utf8.GetBytes($HookText))
        $configText = '{"webhook_url": "' + (ConvertTo-JsonText $WebhookUrl) + '", "webhook_secret": "' + (ConvertTo-JsonText $WebhookSecret) + '"}' + "`n"
        Set-FileBytes $ConfigPath ($Utf8.GetBytes($configText))
    } catch {
        Write-Output ('Not installed: ' + $_.Exception.Message)
        exit 1
    }
}

# ---- this account's hooks.json ----
$failed = $false
try {
    $result = Update-Hooks
    Write-Output ($Label + ': ' + $result)
} catch {
    $failed = $true
    Write-Output ($Label + ': SKIPPED, ' + $_.Exception.Message)
}

if ($Action -eq 'uninstall') {
    try {
        # Without its config the hook sends nothing and exits quietly.
        Remove-File $ConfigPath
        Remove-File ($ConfigPath + '.axia-tmp')
        Remove-File ($HookPath + '.axia-tmp')
        # Beside a hooks.json that is gone, this is its only copy, which could not be put back.
        if ([System.IO.File]::Exists($HooksPath)) { Remove-File ($HooksPath + '.axia-tmp') }
        if (-not $failed) {
            Remove-File $HookPath
            try {
                Remove-File $StatePath
            } catch {
                # A hook that is running right now holds it open. It is not worth a failure.
            }
            Remove-EmptyFolder $Dir
            Remove-EmptyFolder (Split-Path -Parent $Dir)
        } else {
            # An entry may still point at the script: without it every event would end in an error.
            Write-Output ('The hook script was kept in ' + $Dir + ' because hooks.json could not be edited. Fix what is listed above and run the uninstall again.')
        }
    } catch {
        $failed = $true
        Write-Output ('Not removed: ' + $_.Exception.Message)
    }
}
if ($failed) { exit 1 }
exit 0
