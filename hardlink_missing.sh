#!/bin/sh
# qBittorrent missing-file repair for qui. Linux, Python 3.9+; no pip packages.
# Existing arguments work: "{name}" "{save_path}" "{progress}" "{hash}"
# Default is diagnostic only. Add --apply to link, recheck and resume at 100%.
# Add --keep-stopped to suppress resume. Already-stopped torrents stay stopped.
# Install Python IN THE QUI CONTAINER using its image/build configuration.
# qui launches programs asynchronously; this script needs no background watcher.
# Logs: /scripts/logs/hardlink/<timestamp>-<hash>-<pid>.log
# Summary: /scripts/logs/hardlink_summary_YYYY-MM-DD.log
# Optional Discord: put the webhook URL in /scripts/discord_webhook.url.
# Also accepts DISCORD_WEBHOOK_URL or DISCORD_WEBHOOK_FILE in environment.
# Sends one final result for --apply runs; dry runs are silent.
# Run with only --test-discord to test delivery without touching any torrent.
#
# Configuration (container environment or command-line options):
#   HL_SEARCH_ROOT=/mnt/truenas-1/hdd01/library/torrents/complete (--search-root PATH)
#   HL_LOG_DIR=/scripts/logs                       (--log-dir PATH)
#   QBIT_URL=http://qbit-0:9000                    (--url URL)
# Without QBIT_URL: infer qbit-N from save_path, port=9000+N (your old rule).
# Optional QBIT_USERNAME + QBIT_PASSWORD: login without logging credentials.
# HL_PATH_MAPS='{"/qbit/media":"/qui/media"}' maps API paths to local paths.
# The supplied save_path is treated as qui's mapped local save path.
# Separate paths need matching mounts/mappings; stale empty temp storage can
# be redirected only after the complete final layout is found locally.
# --timeout SECONDS defaults to 43200 (12 hours); --poll defaults to 2 seconds.
# --help lists options. No automatic dependency installation.
#
# Only missing selected files are linked. Existing files are never replaced.
# If the current temp location is empty for this torrent and every selected
# file already exists at the final save path with the expected size, recover
# the stale path instead. Stop, switch this torrent to Manual management,
# set its download path to its existing save path, confirm, then hash-check.
# Those path/management settings remain in place, including on failure.
# This recovery does not copy/delete data or require cross-filesystem links.
# Search is recursive, case-sensitive, literal basename + exact byte size.
# Fallback recognizes UTF-8 misread as Latin-1 and control-to-underscore
# filename variants. Distinct fallback source inodes are ambiguous: abort.
# Longer matching relative paths rank first. Hash recheck is authoritative.
# Symlink files/directories are skipped. Different filesystems cannot hardlink.
# Do not manually resume an incomplete repair: shared inodes could be written.
# A killed/restarted container interrupts the script; rerun after storage is up.
if ! command -v python3 >/dev/null 2>&1; then
    echo 'ERROR: python3 is required in the container running qui. No repair was attempted.' >&2
    exit 127
fi
exec python3 - "$@" <<'PYTHON'
import argparse
import collections
import datetime as dt
import errno
import fcntl
import hashlib
import http.cookiejar
import json
import os
from pathlib import Path, PurePosixPath
import re
import signal
import socket
import stat
import sys
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request


class RepairError(Exception):
    pass


def stopped(state):
    return state.lower().startswith(('stopped', 'paused'))


def checking(state):
    return 'checking' in state.lower()


def stamp():
    return dt.datetime.now().astimezone().isoformat(timespec='seconds')


def under(path, root):
    return path == root or root in path.parents


def regular(path):
    try:
        s = path.lstat()
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(s.st_mode):
        raise RepairError('Not a regular file (or is a symlink): ' + repr(str(path)))
    return s


class API:
    def __init__(self, url, torrent_hash, log):
        parsed = urllib.parse.urlsplit(url)
        if parsed.scheme not in ('http', 'https') or not parsed.hostname or parsed.username or parsed.password:
            raise RepairError('Use an http(s) API URL without embedded credentials.')
        self.url, self.hash, self.log = url.rstrip('/'), torrent_hash, log
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}),
            urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
        user, password = os.environ.get('QBIT_USERNAME'), os.environ.get('QBIT_PASSWORD')
        if user is not None or password is not None:
            if user is None or password is None:
                raise RepairError('Set both QBIT_USERNAME and QBIT_PASSWORD.')
            if self.call('auth/login', {'username': user, 'password': password}, post=True).strip() != 'Ok.':
                raise RepairError('qBittorrent login rejected; check credentials.')
        version = self.call('app/version').strip()
        m = re.match(r'^v?(\d+)\.(\d+)', version)
        if not m or int(m[1]) < 4:
            raise RepairError('Unexpected qBittorrent version response: ' + repr(version[:100]))
        self.stop_method, self.start_method = ('stop', 'start') if int(m[1]) >= 5 else ('pause', 'resume')
        self.stop_filter = 'stopped' if (int(m[1]), int(m[2])) >= (4, 6) else 'paused'
        self.log('API', 'Connected', url=self.url, version=version)

    def call(self, endpoint, params=None, post=False, as_json=False):
        encoded = urllib.parse.urlencode(params or {})
        url = self.url + '/api/v2/' + endpoint
        req = urllib.request.Request(url + (('?' + encoded) if encoded and not post else ''),
            data=encoded.encode() if post else None,
            headers={'Referer': self.url + '/', 'Content-Type': 'application/x-www-form-urlencoded'})
        try:
            with self.opener.open(req, timeout=20) as response:
                body = response.read().decode('utf-8')
        except urllib.error.HTTPError as e:
            detail = e.read(300).decode('utf-8', 'replace')
            raise RepairError(f'API {endpoint}: HTTP {e.code}; {detail!r}. Check API address/authentication.') from e
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            raise RepairError(f'API {endpoint}: {e}') from e
        if post:
            self.log('API', 'POST accepted', endpoint=endpoint)
        if as_json:
            try:
                return json.loads(body)
            except ValueError as e:
                raise RepairError(f'API {endpoint}: invalid JSON: {body[:200]!r}') from e
        return body

    def info(self):
        rows = self.call('torrents/info', {'hashes': self.hash}, as_json=True)
        if not isinstance(rows, list) or len(rows) != 1 or str(rows[0].get('hash', '')).lower() != self.hash:
            raise RepairError('Expected exactly this torrent hash; wrong instance or torrent was removed.')
        return rows[0]

    def files(self):
        rows = self.call('torrents/files', {'hash': self.hash}, as_json=True)
        if not isinstance(rows, list) or not rows:
            raise RepairError('No file list returned; metadata may be missing.')
        return rows

    def action(self, name):
        self.call('torrents/' + name, {'hashes': self.hash}, post=True)

    def is_stopped(self, info):
        if stopped(info['state']):
            return True
        # missingFiles/error have precedence over the displayed stopped state.
        # qBittorrent's stopped filter tests its internal isStopped flag.
        rows = self.call('torrents/info', {'hashes': self.hash, 'filter': self.stop_filter}, as_json=True)
        if not isinstance(rows, list) or any(str(r.get('hash', '')).lower() != self.hash for r in rows):
            raise RepairError('Unexpected stopped-filter API response.')
        return len(rows) == 1

    def stop(self):
        self.action(self.stop_method)
        deadline = time.monotonic() + 45
        while time.monotonic() < deadline:
            item = self.info()
            if not checking(item['state']) and item['state'] != 'moving' and self.is_stopped(item):
                self.log('STATE', 'Stopped state confirmed', state=item['state'])
                return item
            time.sleep(0.5)
        raise RepairError('Stop was requested, but no stopped/paused state was confirmed. No linking allowed.')


def storage_base(info, props, local_save, log, require_exists=True):
    maps = json.loads(os.environ.get('HL_PATH_MAPS', '{}'))
    if not isinstance(maps, dict) or not all(isinstance(k, str) and isinstance(v, str) for k, v in maps.items()):
        raise RepairError('HL_PATH_MAPS must be a JSON object of remote:local path strings.')
    remote_save = Path(info['save_path'])
    if not remote_save.is_absolute() or not local_save.is_absolute():
        raise RepairError('Linux absolute save paths are required.')
    maps[str(remote_save)] = str(local_save)
    download = props.get('download_path') or info.get('download_path') or ''
    content = info.get('content_path') or ''
    bases = [remote_save]
    if download and Path(download) != remote_save:
        bases.append(Path(download))
    if any(not x.is_absolute() for x in bases):
        raise RepairError('API returned a nonabsolute storage path.')
    matches = [b for b in bases if content and under(Path(content), b)]
    if matches:
        selected = max(matches, key=lambda p: len(p.parts))
    elif len(bases) == 1 and not content:
        selected = remote_save
    else:
        raise RepairError('Cannot identify current storage from content_path/save_path/download_path. See logged paths.')
    local = selected
    for remote, dest in sorted(maps.items(), key=lambda kv: len(Path(kv[0]).parts), reverse=True):
        if not Path(remote).is_absolute() or not Path(dest).is_absolute():
            raise RepairError('HL_PATH_MAPS requires absolute paths.')
        if under(selected, Path(remote)):
            local = Path(dest) / selected.relative_to(Path(remote))
            break
    if require_exists and not local.is_dir():
        raise RepairError(f'Storage base {str(local)!r} is absent in this container. Check mounts/path mappings; not creating it.')
    log('PATH', 'Selected current storage', remote=str(selected), local=str(local), resolved=str(local.resolve()))
    return local.resolve()


def destination(base, relative):
    raw = relative.split('/')
    if not relative or relative.startswith('/') or any(p in ('', '.', '..') for p in raw):
        raise RepairError('Unsafe/unsupported API relative file path: ' + repr(relative))
    dest = base.joinpath(*raw)
    for parent in reversed(dest.parents):
        if under(parent, base) and parent.is_symlink():
            raise RepairError('Destination parent is a symlink: ' + repr(str(parent)))
    return dest


def final_path_candidate(base, local_save, files, log):
    """Prefer an existing complete layout to copying it back to stale temp storage."""
    if not local_save.is_absolute() or not local_save.is_dir():
        return None
    final = local_save.resolve()
    if final == base:
        return None
    if under(base, final) or under(final, base):
        log('PATH_SKIP', 'Current and final storage overlap; automatic path recovery disabled')
        return None
    selected = [r for r in files if int(r.get('priority', 1)) != 0]
    if not selected:
        return None
    snapshot = []
    for row in selected:
        dest = destination(final, row['name'])
        s = regular(dest)
        if s is None or s.st_size != row['size']:
            log('PATH_SKIP', 'Final save folder does not contain every selected file at its expected size',
                path=str(dest), expected=row['size'], actual=s.st_size if s else None)
            return None
        snapshot.append((row, s))
    # setDownloadPath is a storage operation, not merely a label change.
    # Only use it automatically when there is no torrent payload to move from
    # the old path. Include skipped and unfinished files, not just selected ones.
    for row in files:
        old = destination(base, row['name'])
        variants = {old, old.with_name(old.name + '.!qB'),
            old.parent / '.unwanted' / old.name,
            old.parent / '.unwanted' / (old.name + '.!qB')}
        for path in variants:
            if os.path.lexists(path):
                raise RepairError('Complete files exist at the final save path, but torrent data also exists '
                    'at the old path. Refusing an automatic merge; inspect: ' + repr(str(path)))
    log('PATH_PLAN', 'All selected files are already at final save path; recover stale storage reference',
        current=str(base), final=str(final), selected=len(selected),
        final_device=final.stat().st_dev, current_exists=base.is_dir())
    return final, snapshot


def verify_final_snapshot(final, snapshot):
    for row, before in snapshot:
        path = destination(final, row['name'])
        current = regular(path)
        if current is None or (current.st_dev, current.st_ino, current.st_size, current.st_mtime_ns) != (
                before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns):
            raise RepairError('Final file changed during path recovery; left stopped: ' + repr(str(path)))


def recover_final_path(api, info, base, local_save, files, recovery, args, log):
    final, snapshot = recovery
    verify_final_snapshot(final, snapshot)
    # Check absence again after stopping, in case data appeared during planning.
    if final_path_candidate(base, local_save, files, log) is None:
        raise RepairError('Final save layout changed before path recovery. Left stopped; rerun.')
    log('PATH_CHANGE', 'Pinning this torrent to its final save folder; settings remain in Manual mode',
        old_auto_tmm=info.get('auto_tmm'), old_download_path=info.get('download_path'),
        save_path=info['save_path'])
    if info.get('auto_tmm'):
        api.call('torrents/setAutoManagement', {'hashes': args.hash, 'enable': 'false'}, post=True)
    # Auto management can otherwise ignore setDownloadPath while returning HTTP 200.
    if api.info().get('auto_tmm') is not False:
        raise RepairError('Manual torrent management was not confirmed. Left stopped; no path request sent.')
    api.call('torrents/setDownloadPath', {'id': args.hash, 'path': info['save_path']}, post=True)
    started = time.monotonic()
    previous, last_report = None, started
    # There is no payload to transfer; do not wait the full recheck timeout
    # if a version/plugin accepts the request without updating storage.
    while time.monotonic() - started < min(args.timeout, 300):
        row = api.info()
        props = api.call('torrents/properties', {'hash': args.hash}, as_json=True)
        download = props.get('download_path') or row.get('download_path') or ''
        marker = (row['state'], row.get('content_path'), download, row.get('auto_tmm'))
        if marker != previous or time.monotonic() - last_report >= 60:
            log('PATH_WAIT', 'Waiting for qBittorrent to use the final folder', state=row['state'],
                content_path=row.get('content_path'), download_path=download, auto_tmm=row.get('auto_tmm'))
            previous, last_report = marker, time.monotonic()
        if row.get('save_path') != info['save_path'] or row.get('auto_tmm') is not False:
            raise RepairError('Save path/management changed during recovery; inspect other automation. Left stopped.')
        if row['state'] != 'moving' and not checking(row['state']):
            if not api.is_stopped(row):
                api.stop()
                raise RepairError('Torrent unexpectedly started during path recovery; stopped again.')
            content = row.get('content_path') or ''
            if (download and Path(download) == Path(info['save_path']) and content and
                    under(Path(content), Path(info['save_path']))):
                # The API request may succeed without changing actual storage;
                # content_path, not just download_path, must confirm completion.
                active = storage_base(row, props, local_save, lambda *a, **kw: None, require_exists=False)
                if active == final:
                    verify_final_snapshot(final, snapshot)
                    log('PATH_RECOVERED', 'Final storage confirmed; ready for full hash recheck',
                        path=str(final), auto_tmm=False, files=len(snapshot))
                    return
        time.sleep(args.poll)
    raise RepairError('Path recovery timed out; qBittorrent did not confirm the final storage location. '
        'Torrent was stopped; Manual management/path changes may remain. Inspect this log before retrying.')


def encoding_aliases(name):
    """One known encoding mistake, not fuzzy/size-only filename matching.

    Some torrent names contain UTF-8 bytes decoded as Latin-1, with control
    characters then replaced by underscores. Derive these aliases FORWARD
    from a source name; the lossy underscore replacement cannot be reversed.
    Invalid-byte filesystem names (surrogate escapes) are not guessed at.
    """
    if name.isascii():
        return set()
    try:
        misdecoded = name.encode('utf-8').decode('latin-1')
    except UnicodeError:
        return set()
    def sanitized(value):
        return ''.join('_' if ord(c) < 32 or 127 <= ord(c) <= 159 else c for c in value)
    return {misdecoded, sanitized(misdecoded), sanitized(name)} - {name}


def scan_sources(root, wanted, log):
    found = collections.defaultdict(list)
    dirs_count = files_count = errors = 0
    last_report = time.monotonic()
    def scan_error(e):
        nonlocal errors
        errors += 1
        log('SCAN_ERROR', str(e))
    for folder, dirs, files in os.walk(root, followlinks=False, onerror=scan_error):
        dirs_count += 1
        dirs[:] = sorted(d for d in dirs if d != '.unwanted' and not (Path(folder) / d).is_symlink())
        for name in files:
            files_count += 1
            matches = {name} if name in wanted else set()
            matches.update(alias for alias in encoding_aliases(name) if alias in wanted)
            if not matches:
                continue
            path = Path(folder) / name
            try:
                s = path.lstat()
                if stat.S_ISREG(s.st_mode):
                    for target_name in sorted(matches):
                        if s.st_size in wanted[target_name]:
                            found[(target_name, s.st_size)].append((path, s))
            except OSError as e:
                scan_error(e)
        if time.monotonic() - last_report >= 60:
            log('SCAN', 'Still searching', directories=dirs_count, files=files_count, errors=errors)
            last_report = time.monotonic()
    log('SCAN', 'Search finished', directories=dirs_count, files=files_count, errors=errors,
        candidates=sum(map(len, found.values())))
    return found


def suffix_score(source, relative):
    score = 0
    for a, b in zip(reversed(source.parts), reversed(PurePosixPath(relative).parts)):
        if a != b:
            break
        score += 1
    return score


def wait_recheck(api, args, log):
    started = time.monotonic()
    observed = False
    previous = None
    last_report = started
    while time.monotonic() - started < args.timeout:
        row = api.info()
        state = row['state']
        marker = (state, round(float(row.get('progress', 0)), 4))
        if marker != previous or time.monotonic() - last_report >= 60:
            log('RECHECK', 'Waiting', state=state, progress=row.get('progress'),
                amount_left=row.get('amount_left'), observed_checking=observed)
            previous, last_report = marker, time.monotonic()
        if checking(state):
            observed = True
        elif observed and state == 'moving':
            pass  # Completion can move data from download_path to save_path.
        elif observed:
            if not stopped(state):
                api.stop()
                raise RepairError('Torrent left checking in an unexpected non-stopped state; stop requested. Check other automation.')
            return row
        elif time.monotonic() - started >= min(120, args.timeout):
            raise RepairError('Recheck start was not observed (may have finished between polls). Not claiming success or auto-resuming.')
        time.sleep(args.poll)
    raise RepairError('Recheck timed out. No automatic resume.')


def repair(args, log):
    root = Path(args.search_root)
    local_save = Path(args.save_path)
    if not root.is_absolute() or not root.is_dir():
        raise RepairError(f'Search root {str(root)!r} is not an accessible directory inside this container.')
    # An explicit scandir exposes permission errors instead of hiding them.
    with os.scandir(root) as entries:
        sample = [entry.name for _, entry in zip(range(15), entries)]
    log('ENV', 'Execution environment', hostname=socket.gethostname(), uid=os.getuid(), gid=os.getgid(),
        search_root=str(root), search_root_real=str(root.resolve()), root_entries=sample,
        save_path_argument=args.save_path, progress_argument=args.progress)
    root = root.resolve()
    url = args.url
    if not url:
        instances = set(re.findall(r'(?:^|/)(qbit-\d+)(?=/|$)', args.save_path))
        if len(instances) != 1:
            raise RepairError('Cannot infer exactly one qbit-N instance. Supply --url or QBIT_URL.')
        instance = instances.pop()
        url = 'http://' + instance + ':' + str(9000 + int(instance[5:]))
        log('API', 'Using your existing instance/port convention; verify if different', url=url)
    api = API(url, args.hash, log)
    lock_id = hashlib.sha256((api.url + '/' + args.hash).encode()).hexdigest()
    with open(Path(args.log_dir) / ('repair-' + lock_id + '.lock'), 'a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RepairError('Another repair is already running for this torrent and API URL.')
        # Serialize disk scans and link creation across torrents; rechecks may queue.
        with open(Path(args.log_dir) / 'hardlink_scan.lock', 'a') as scan_lock:
            log('LOCK', 'Waiting for filesystem scan/link lock')
            fcntl.flock(scan_lock, fcntl.LOCK_EX)
            info = api.info()
            props = api.call('torrents/properties', {'hash': args.hash}, as_json=True)
            log('TORRENT', 'Live API metadata', name=info.get('name'), state=info['state'],
                progress=info.get('progress'), save_path=info.get('save_path'),
                content_path=info.get('content_path'), download_path=props.get('download_path'),
                auto_tmm=info.get('auto_tmm'))
            if checking(info['state']) or info['state'] in ('moving', 'metaDL', 'forcedMetaDL', 'unknown'):
                raise RepairError('Torrent is busy or lacks a usable state; retry after it settles.')
            preserve_stop = api.is_stopped(info)
            log('STATE', 'Original stopped flag', stopped=preserve_stop, display_state=info['state'])
            base = storage_base(info, props, local_save, log, require_exists=False)
            files = api.files()
            selected = [f for f in files if int(f.get('priority', 1)) != 0]
            if not selected:
                raise RepairError('No selected files; nothing to repair.')
            recovery = final_path_candidate(base, local_save, files, log)
            if recovery is not None:
                original_base = base
                base = recovery[0]
            elif not base.is_dir():
                raise RepairError(f'Storage base {str(base)!r} is absent in this container, and a complete final '
                    'save layout was not found. Check mounts/path mappings; not creating it.')
            missing, conflicts = [], []
            for row in selected:
                dest = destination(base, row['name'])
                s = regular(dest)
                if s is None:
                    missing.append((row, dest))
                    log('MISSING', 'Expected file absent', path=str(dest), size=row['size'])
                elif s.st_size != row['size']:
                    conflicts.append(dest)
                    log('CONFLICT', 'Existing file has different size; will not overwrite', path=str(dest),
                        actual=s.st_size, expected=row['size'])
                else:
                    log('EXISTS', 'Expected file already present; recheck will verify content', path=str(dest), size=s.st_size)
            if conflicts:
                raise RepairError('Existing-file size conflicts require inspection; no files changed.')
            wanted = collections.defaultdict(set)
            for row, _ in missing:
                if row['size']:
                    wanted[PurePosixPath(row['name']).name].add(row['size'])
            candidates = scan_sources(root, wanted, log) if wanted else {}
            plan, unresolved = [], []
            for row, dest in missing:
                if row['size'] == 0:
                    plan.append((None, dest, row, None))
                    log('PLAN', 'Create missing empty file', destination=str(dest))
                    continue
                expected_name = PurePosixPath(row['name']).name
                available = candidates.get((expected_name, row['size']), [])
                parent = dest.parent
                while not parent.exists():
                    parent = parent.parent
                device = parent.stat().st_dev
                available = [(p, s) for p, s in available if p != dest and s.st_dev == device]
                exact = [(p, s) for p, s in available if p.name == expected_name]
                if exact:
                    available = exact
                elif available and len({(s.st_dev, s.st_ino) for _, s in available}) != 1:
                    unresolved.append(dest)
                    log('AMBIGUOUS_SOURCE', 'Encoding variants point to distinct source files; not guessing',
                        destination=str(dest), size=row['size'], candidates=len(available))
                    continue
                available.sort(key=lambda pair: (-suffix_score(pair[0], row['name']), str(pair[0])))
                if not available:
                    unresolved.append(dest)
                    log('NO_SOURCE', 'No exact-name or supported encoding-variant source with matching size on destination filesystem',
                        destination=str(dest), size=row['size'],
                        matching_files_on_all_devices=len(candidates.get((PurePosixPath(row['name']).name, row['size']), [])))
                    continue
                src, s = available[0]
                if src.name != expected_name:
                    log('NAME_VARIANT', 'Known filename encoding variant; full hash recheck still required',
                        source_name=src.name, expected_name=expected_name)
                log('PLAN', 'Hardlink candidate (content still requires recheck)', source=str(src), destination=str(dest),
                    size=row['size'], candidates=len(available), source_device=s.st_dev, source_inode=s.st_ino)
                plan.append((src, dest, row, s))
            if unresolved:
                raise RepairError(f'{len(unresolved)} selected file(s) unresolved. Check names, mounts, permissions and filesystem boundaries. No repair applied.')
            if not args.apply:
                log('DRY_RUN', 'Plan complete; no torrent/file changes. Add --apply to repair.',
                    selected=len(selected), missing=len(missing), planned=len(plan),
                    recover_final_path=recovery is not None)
                return 'DRY_RUN_OK'
            # Capture latest state immediately before stopping; do not override a
            # stop that a user applied during a potentially long filesystem scan.
            latest = api.info()
            for field in ('save_path', 'content_path', 'download_path', 'auto_tmm'):
                if latest.get(field) != info.get(field):
                    raise RepairError('Torrent storage changed during scan; rerun.')
            preserve_stop = preserve_stop or api.is_stopped(latest)
            if checking(latest['state']) or latest['state'] == 'moving':
                raise RepairError('Torrent became busy during scan; rerun.')
            api.stop()
            # Also detect per-file renames/priority changes during the scan.
            signature = lambda rows: sorted((r['name'], r['size'], r.get('priority', 1)) for r in rows)
            if signature(api.files()) != signature(files):
                raise RepairError('File list/selection changed during scan. Left stopped; rerun.')
            if recovery is not None:
                recover_final_path(api, info, original_base, local_save, files, recovery, args, log)
            for src, dest, row, initial_stat in plan:
                destination(base, row['name'])
                dest.parent.mkdir(parents=True, exist_ok=True)
                if os.path.lexists(dest):
                    raise RepairError('Destination appeared during repair; not overwriting: ' + repr(str(dest)))
                if src is None:
                    with open(dest, 'xb'):
                        pass
                else:
                    current = regular(src)
                    if current is None or (current.st_dev, current.st_ino, current.st_size, current.st_mtime_ns) != (
                            initial_stat.st_dev, initial_stat.st_ino, row['size'], initial_stat.st_mtime_ns):
                        raise RepairError('Source changed during scan: ' + repr(str(src)))
                    try:
                        os.link(src, dest, follow_symlinks=False)
                    except OSError as e:
                        if e.errno == errno.EXDEV:
                            raise RepairError('Hardlink crosses a filesystem/mount boundary: ' + repr(str(src)) + ' -> ' + repr(str(dest))) from e
                        raise
                    if not os.path.samefile(src, dest):
                        raise RepairError('Hardlink inode verification failed: ' + repr(str(dest)))
                log('LINKED', 'Created missing file', source=str(src) if src else None, destination=str(dest))
        # Release filesystem lock, retaining the per-torrent lock through recheck.
        api.action('recheck')
        result = wait_recheck(api, args, log)
        verified_files = api.files()
        verified_selected = [f for f in verified_files if int(f.get('priority', 1)) != 0]
        if (float(result.get('progress', 0)) < 1 or int(result.get('amount_left', -1)) != 0 or
                not verified_selected or any(float(f.get('progress', 0)) < 1 for f in verified_selected)):
            raise RepairError('Recheck did not reach 100% of selected files. Left stopped. Do not resume partial hardlinked data.')
        if preserve_stop or args.keep_stopped:
            log('SUCCESS', 'Verified 100%; left stopped as requested/originally found')
            return 'VERIFIED_STOPPED'
        api.action(api.start_method)
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            row = api.info()
            if row['state'] in ('uploading', 'stalledUP', 'queuedUP', 'forcedUP') and float(row.get('progress', 0)) >= 1:
                log('SUCCESS', 'Verified 100% and resume state confirmed', state=row['state'])
                return 'VERIFIED_RESUMED'
            if row['state'] in ('downloading', 'stalledDL', 'forcedDL', 'queuedDL', 'missingFiles', 'error'):
                api.stop()
                raise RepairError('Unexpected state after resume; stopped again.')
            time.sleep(args.poll)
        api.stop()
        raise RepairError('Resume did not reach a seeding/queued-upload state; stopped again. Check share limits/other automation.')



def notify_discord(args, status, path, log):
    """Optional final notification. Never change the repair result on failure."""
    if not args.apply:
        return
    try:
        webhook = os.environ.get('DISCORD_WEBHOOK_URL', '').strip()
        if not webhook:
            secret = Path(os.environ.get('DISCORD_WEBHOOK_FILE', '/scripts/discord_webhook.url'))
            try:
                webhook = secret.read_text(encoding='utf-8').strip()
            except FileNotFoundError:
                return
        if not webhook:
            return
        url = urllib.parse.urlsplit(webhook)
        if (url.scheme != 'https' or url.hostname not in
                ('discord.com', 'canary.discord.com', 'ptb.discord.com') or
                url.username or url.password or url.port not in (None, 443) or
                not re.fullmatch(r'/api/(?:v\d+/)?webhooks/\d+/[A-Za-z0-9_.-]+/?', url.path)):
            log('DISCORD_ERROR', 'Invalid Discord webhook URL in configuration; URL not logged.')
            return
        linked = 0
        recovered_path = False
        last_error = ''
        started = None
        with open(path, encoding='utf-8') as source:
            for line in source:
                if started is None:
                    started = dt.datetime.fromisoformat(line.split(' ', 1)[0])
                if ' [LINKED] ' in line:
                    linked += 1
                if ' [PATH_RECOVERED] ' in line:
                    recovered_path = True
                if ' [ERROR] ' in line:
                    last_error = line.split(' [ERROR] ', 1)[1].strip()
        elapsed = max(0, int((dt.datetime.now().astimezone() - started).total_seconds())) if started else 0
        titles = {
            'VERIFIED_RESUMED': ('Repair verified - resumed', 0x2ECC71),
            'VERIFIED_STOPPED': ('Repair verified - left stopped', 0x3498DB),
            'FAILED': ('Repair failed - inspect log', 0xE74C3C),
            'DISCORD_TEST': ('Discord notification test - connection working', 0x3498DB),
        }
        title, color = titles.get(status, (status, 0xF1C40F))
        instances = re.findall(r'(?:^|/)(qbit-\d+)(?=/|$)', args.save_path)
        fields = [
            {'name': 'Torrent', 'value': args.name[:1000] or '(unnamed)'},
            {'name': 'Instance', 'value': ', '.join(instances)[:1000] or 'See log', 'inline': True},
            {'name': 'Files linked/created', 'value': str(linked), 'inline': True},
            {'name': 'Elapsed', 'value': f'{elapsed // 60}m {elapsed % 60}s', 'inline': True},
            {'name': 'Hash', 'value': args.hash},
            {'name': 'Log file', 'value': Path(path).name[:1000]},
        ]
        if last_error:
            fields.append({'name': 'Reason', 'value': last_error[:1000]})
        elif recovered_path:
            fields.append({'name': 'Path recovery', 'value': 'Reused files already in the final save folder; Manual management.'})
        payload = {
            'username': 'qBittorrent Repairs',
            'allowed_mentions': {'parse': []},
            'embeds': [{
                'title': title,
                'color': color,
                'fields': fields,
                'timestamp': dt.datetime.now(dt.timezone.utc).isoformat(),
            }],
        }
        query = dict(urllib.parse.parse_qsl(url.query, keep_blank_values=True))
        query['wait'] = 'true'
        endpoint = urllib.parse.urlunsplit((url.scheme, url.netloc, url.path,
            urllib.parse.urlencode(query), ''))
        # Do not forward tokens/payload to a redirected endpoint.
        class NoRedirect(urllib.request.HTTPRedirectHandler):
            def redirect_request(self, req, fp, code, msg, headers, newurl):
                return None
        sender = urllib.request.build_opener(NoRedirect())
        req = urllib.request.Request(endpoint, data=json.dumps(payload).encode('utf-8'),
            headers={'Content-Type': 'application/json', 'User-Agent': 'qbit-hardlink-repair/1.1'},
            method='POST')
        for attempt in range(2):
            try:
                with sender.open(req, timeout=10) as response:
                    reply = json.loads(response.read().decode('utf-8'))
                if not isinstance(reply, dict) or not reply.get('id'):
                    log('DISCORD_ERROR', 'Discord did not confirm a message ID; repair result unchanged.')
                    return
                log('DISCORD', 'Final notification delivered', result=status)
                return True
            except urllib.error.HTTPError as e:
                if e.code == 429 and attempt == 0:
                    try:
                        retry = float(json.loads(e.read(4096)).get('retry_after', 0))
                    except (ValueError, TypeError, AttributeError):
                        retry = 0
                    if 0 < retry <= 10:
                        time.sleep(retry + 0.1)
                        continue
                log('DISCORD_ERROR', 'Discord request failed; repair result unchanged.', http_status=e.code)
                return
    except Exception as e:
        # URLError wraps the useful DNS/TLS/socket exception in .reason.
        # Classify it and log numeric codes, never arbitrary exception text:
        # proxy/network exception messages can contain the URL or its token.
        import ssl
        cause = e.reason if isinstance(e, urllib.error.URLError) else e
        details = {'error_type': type(e).__name__, 'cause_type': type(cause).__name__}
        if isinstance(getattr(cause, 'errno', None), int):
            details['errno'] = cause.errno
        if isinstance(cause, ssl.SSLCertVerificationError):
            message = 'TLS certificate verification failed. Check the container CA certificates and clock.'
            if isinstance(getattr(cause, 'verify_code', None), int):
                details['verify_code'] = cause.verify_code
        elif isinstance(cause, socket.gaierror):
            message = 'DNS lookup failed for Discord or the configured proxy. Check container DNS and outbound access.'
        elif isinstance(cause, (TimeoutError, socket.timeout)):
            message = 'Connection/read timed out. Check container outbound HTTPS, routing and proxy settings.'
        elif isinstance(cause, ssl.SSLError):
            message = 'TLS connection failed. Check outbound HTTPS and any TLS-inspecting proxy.'
        elif isinstance(cause, ConnectionRefusedError):
            message = 'Connection refused. Check outbound HTTPS and proxy settings.'
        elif isinstance(cause, FileNotFoundError):
            message = 'Required file was not found. Check webhook/log files and TLS certificate configuration.'
        elif isinstance(cause, PermissionError):
            message = 'Access denied. Check webhook/log file permissions and container network restrictions.'
        else:
            message = 'Notification connection/configuration failed. Check network, proxy and TLS configuration.'
        log('DISCORD_ERROR', message + ' Repair result unchanged.', **details)
    return False


def test_discord():
    """Exercise the same sender and configuration without opening the qBit API."""
    os.umask(0o027)
    logdir = Path(os.environ.get('HL_LOG_DIR', '/scripts/logs')) / 'hardlink'
    logdir.mkdir(parents=True, exist_ok=True)
    filename = 'discord-test-' + dt.datetime.now().strftime('%Y%m%d-%H%M%S-%f') + '-' + str(os.getpid()) + '.log'
    path = logdir / filename
    args = argparse.Namespace(apply=True, name='Discord notification test', save_path='', hash='0' * 40)
    with path.open('x', encoding='utf-8', buffering=1) as output:
        def log(kind, message, **fields):
            line = stamp() + ' [' + kind + '] ' + message
            if fields:
                line += ' ' + json.dumps(fields, ensure_ascii=True, sort_keys=True)
            output.write(line + '\n')
            output.flush()
            print(line, flush=True)
        log('START', 'Testing Discord delivery using the configured webhook', log=str(path))
        sent = notify_discord(args, 'DISCORD_TEST', path, log)
        if not sent:
            log('TEST_FAILED', 'No confirmed delivery. See error above; if none, configure DISCORD_WEBHOOK_URL '
                'or the webhook file (default /scripts/discord_webhook.url).')
        return 0 if sent else 1



def main():
    p = argparse.ArgumentParser(description='Repair missing files from other local torrent copies. Default: dry run.')
    p.add_argument('name')
    p.add_argument('save_path')
    p.add_argument('progress', help='Accepted for compatibility; live API progress is authoritative')
    p.add_argument('hash')
    p.add_argument('--apply', action='store_true')
    p.add_argument('--keep-stopped', action='store_true')
    p.add_argument('--search-root', default=os.environ.get('HL_SEARCH_ROOT', '/mnt/truenas-1/hdd01/library/torrents/complete'))
    p.add_argument('--log-dir', default=os.environ.get('HL_LOG_DIR', '/scripts/logs'))
    p.add_argument('--url', default=os.environ.get('QBIT_URL'))
    p.add_argument('--timeout', type=float, default=43200)
    p.add_argument('--poll', type=float, default=2)
    args = p.parse_args()
    args.hash = args.hash.lower()
    if not re.fullmatch(r'(?:[0-9a-f]{40}|[0-9a-f]{64})', args.hash):
        p.error('hash must be 40 or 64 hexadecimal characters')
    if args.poll <= 0 or args.timeout <= 0:
        p.error('poll and timeout must be positive')
    os.umask(0o027)
    logdir = Path(args.log_dir)
    (logdir / 'hardlink').mkdir(parents=True, exist_ok=True)
    filename = dt.datetime.now().strftime('%Y%m%d-%H%M%S-%f') + '-' + args.hash[:12] + '-' + str(os.getpid()) + '.log'
    path = logdir / 'hardlink' / filename
    with open(path, 'x', encoding='utf-8', buffering=1) as output:
        def log(kind, message, **fields):
            output.write(stamp() + ' [' + kind + '] ' + message +
                (' ' + json.dumps(fields, ensure_ascii=True, sort_keys=True) if fields else '') + '\n')
            output.flush()
        print('Repair log: ' + str(path), flush=True)
        log('START', 'Repair invocation', name=args.name, hash=args.hash, apply=args.apply)
        def interrupted(signum, _frame):
            raise RepairError(f'Interrupted by signal {signum}; no automatic resume. Inspect torrent state before rerunning.')
        signal.signal(signal.SIGTERM, interrupted)
        signal.signal(signal.SIGINT, interrupted)
        status, code = 'FAILED', 1
        try:
            status = repair(args, log)
            code = 0
        except Exception as e:
            log('ERROR', str(e))
            if not isinstance(e, (RepairError, OSError, ValueError)):
                log('TRACEBACK', traceback.format_exc())
        finally:
            log('END', 'Finished', result=status, exit_code=code)
            try:
                summary = logdir / ('hardlink_summary_' + dt.datetime.now().strftime('%Y-%m-%d') + '.log')
                with open(summary, 'a', encoding='utf-8') as out:
                    fcntl.flock(out, fcntl.LOCK_EX)
                    out.write(stamp() + ' ' + json.dumps({'name': args.name, 'hash': args.hash,
                        'result': status, 'log': str(path)}, ensure_ascii=True) + '\n')
                    out.flush()
            except OSError as e:
                log('LOG_ERROR', 'Could not append summary', error=str(e))
        notify_discord(args, status, path, log)
        print(status + ': ' + str(path), flush=True)
        return code


if __name__ == '__main__':
    sys.exit(test_discord() if sys.argv[1:] == ['--test-discord'] else main())
PYTHON
