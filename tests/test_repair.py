"""Run the real shell/Python entry point against a local qBittorrent API fixture.

All media and logs are temporary. Verification is simulated from fixture bytes;
these tests do not run libtorrent or contact qBittorrent, trackers, or Discord.
"""
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit


SCRIPT = Path(__file__).resolve().parents[1] / 'hardlink_missing.sh'
TORRENT_HASH = 'a' * 40
PAYLOAD = b'fixture media bytes\n'


class Fixture:
    def __init__(self, directory):
        self.root = Path(directory)
        self.search = self.root / 'sources'
        self.save = self.root / 'complete'
        self.logs = self.root / 'logs'
        for path in (self.search, self.save, self.logs):
            path.mkdir()
        self.active = self.save
        self.download = self.save
        self.auto_tmm = True
        self.stopped = False
        self.display = 'missingFiles'
        self.version = 'v5.2.4'
        self.entries = [{'index': 0, 'name': 'Release/episode.mkv',
                         'size': len(PAYLOAD), 'priority': 1}]
        self.payloads = {0: PAYLOAD}
        self.calls = []
        self.checking_reads = 0
        self.did_check = False
        self.observe_check = True
        self.progress_override = None
        self.start_state = 'uploading'
        self.fail_endpoint = None
        self.on_stop = None
        self.change_file_list = False
        self.files_calls = 0
        self.changed_storage = False
        self.info_calls = 0

    @property
    def target(self):
        return self.save / self.entries[0]['name']

    def source(self, name='episode.mkv', data=PAYLOAD, folder='seed'):
        path = self.search / folder / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def file_rows(self):
        rows = []
        for entry in self.entries:
            path = self.active / entry['name']
            valid = (self.did_check and path.is_file() and
                     path.read_bytes() == self.payloads[entry['index']])
            rows.append(dict(entry, progress=1.0 if valid else 0.0))
        return rows

    def info(self, filtered=False):
        if not filtered:
            self.info_calls += 1
        state = self.display
        if self.checking_reads and not filtered:
            self.checking_reads -= 1
            state = 'checkingDL'
        selected = [r for r in self.file_rows() if r['priority']]
        complete = bool(selected) and all(r['progress'] == 1 for r in selected)
        progress = 1.0 if complete else 0.0
        if self.did_check and self.progress_override is not None:
            progress = self.progress_override
        save = self.save
        if self.changed_storage and self.info_calls >= 2:
            save = self.root / 'changed-by-another-actor'
        return {'hash': TORRENT_HASH, 'name': 'Fixture', 'state': state,
                'save_path': str(save), 'content_path': str(self.active / 'Release'),
                'download_path': str(self.download), 'auto_tmm': self.auto_tmm,
                'progress': progress, 'amount_left': 0 if progress == 1 else 1}


@contextlib.contextmanager
def api_server(fixture):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def respond(self, value, code=200):
            data = (value if isinstance(value, str) else json.dumps(value)).encode()
            self.send_response(code)
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            parsed = urlsplit(self.path)
            endpoint = parsed.path.removeprefix('/api/v2/')
            params = parse_qs(parsed.query)
            fixture.calls.append(('GET', endpoint, params))
            if endpoint == fixture.fail_endpoint:
                return self.respond('Simulated failure', 500)
            if endpoint == 'app/version':
                return self.respond(fixture.version)
            if endpoint == 'torrents/info':
                filtered = 'filter' in params
                rows = [fixture.info(filtered)] if not filtered or fixture.stopped else []
                return self.respond(rows)
            if endpoint == 'torrents/properties':
                return self.respond({'download_path': str(fixture.download)})
            if endpoint == 'torrents/files':
                fixture.files_calls += 1
                rows = fixture.file_rows()
                if fixture.change_file_list and fixture.files_calls >= 2:
                    rows[0]['name'] = 'Release/renamed-by-another-actor.mkv'
                return self.respond(rows)
            return self.respond('Unknown endpoint', 404)

        def do_POST(self):
            endpoint = urlsplit(self.path).path.removeprefix('/api/v2/')
            params = parse_qs(self.rfile.read(int(self.headers['Content-Length'])).decode())
            fixture.calls.append(('POST', endpoint, params))
            if endpoint == fixture.fail_endpoint:
                return self.respond('Simulated failure', 500)
            if endpoint in ('torrents/stop', 'torrents/pause'):
                fixture.stopped = True
                if fixture.display in ('downloading', 'uploading'):
                    fixture.display = 'stoppedUP'
                if fixture.on_stop:
                    fixture.on_stop()
            elif endpoint == 'torrents/recheck':
                if not fixture.stopped:
                    return self.respond('Recheck requested before stop', 409)
                fixture.did_check = True
                fixture.checking_reads = 1 if fixture.observe_check else 0
                fixture.display = 'stoppedUP'
            elif endpoint in ('torrents/start', 'torrents/resume'):
                fixture.stopped = False
                fixture.display = fixture.start_state
            elif endpoint == 'torrents/setAutoManagement':
                fixture.auto_tmm = params.get('enable') == ['true']
            elif endpoint == 'torrents/setDownloadPath':
                if params.get('id') != [TORRENT_HASH] or not fixture.stopped:
                    return self.respond('Invalid path recovery request', 409)
                fixture.download = Path(params['path'][0])
                fixture.active = fixture.download
            else:
                return self.respond('Unknown endpoint', 404)
            self.respond('')

    server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    thread = threading.Thread(target=server.serve_forever,
                              kwargs={'poll_interval': 0.01}, daemon=True)
    thread.start()
    try:
        yield 'http://127.0.0.1:' + str(server.server_port)
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=2)


class RepairTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.f = Fixture(self.temp.name)

    def run_script(self, *options, url=None):
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(('HL_', 'QBIT_', 'DISCORD_'))}
        env['DISCORD_WEBHOOK_FILE'] = str(self.f.root / 'no-webhook')
        def run(api_url):
            return subprocess.run(
                ['sh', str(SCRIPT), 'Fixture', str(self.f.save), '0', TORRENT_HASH,
                 '--url', api_url, '--search-root', str(self.f.search),
                 '--log-dir', str(self.f.logs), '--poll', '0.01', '--timeout', '0.3',
                 *options], env=env, capture_output=True, text=True, timeout=5)
        if url is None:
            with api_server(self.f) as api_url:
                result = run(api_url)
        else:
            result = run(url)
        logs = list((self.f.logs / 'hardlink').glob('*.log'))
        self.log = '\n'.join(path.read_text() for path in logs)
        self.output = result.stdout + result.stderr + self.log
        return result

    def actions(self):
        return [endpoint.removeprefix('torrents/')
                for method, endpoint, _ in self.f.calls if method == 'POST']

    def test_default_dry_run_does_not_link_or_mutate_torrent(self):
        source = self.f.source()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, self.output)
        self.assertIn('DRY_RUN_OK', result.stdout)
        self.assertFalse(self.f.target.exists())
        self.assertEqual(self.actions(), [])
        self.assertEqual(source.read_bytes(), PAYLOAD)

    def test_apply_links_stops_rechecks_then_resumes(self):
        source = self.f.source()
        result = self.run_script('--apply')
        self.assertEqual(result.returncode, 0, self.output)
        self.assertTrue(os.path.samefile(source, self.f.target))
        self.assertEqual(self.actions(), ['stop', 'recheck', 'start'])
        self.assertIn('VERIFIED_RESUMED', result.stdout)
        self.assertTrue(any(p.get('filter') == ['stopped'] for _, _, p in self.f.calls))

    def test_original_stop_hidden_by_missing_files_is_preserved(self):
        self.f.stopped = True
        self.f.source()
        result = self.run_script('--apply')
        self.assertEqual(result.returncode, 0, self.output)
        self.assertEqual(self.actions(), ['stop', 'recheck'])
        self.assertTrue(self.f.stopped)

    def test_keep_stopped_prevents_resume(self):
        self.f.source()
        result = self.run_script('--apply', '--keep-stopped')
        self.assertEqual(result.returncode, 0, self.output)
        self.assertIn('VERIFIED_STOPPED', result.stdout)
        self.assertNotIn('start', self.actions())

    def test_ninety_five_percent_never_resumes(self):
        self.f.source()
        self.f.progress_override = 0.95
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.actions(), ['stop', 'recheck'])
        self.assertTrue(self.f.stopped)

    def test_same_size_wrong_content_fails_verification(self):
        source = self.f.source(data=b'x' * len(PAYLOAD))
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(os.path.samefile(source, self.f.target))
        self.assertEqual(self.actions(), ['stop', 'recheck'])
        self.assertTrue(self.f.stopped)
        self.assertEqual(source.read_bytes(), b'x' * len(PAYLOAD))

    def test_existing_size_conflict_is_never_overwritten(self):
        self.f.source()
        self.f.target.parent.mkdir()
        self.f.target.write_bytes(b'keep this altered file')
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.f.target.read_bytes(), b'keep this altered file')
        self.assertEqual(self.actions(), [])

    def test_unresolved_file_aborts_the_whole_plan(self):
        self.f.source()
        self.f.entries.append({'index': 1, 'name': 'Release/absent.mkv',
                               'size': len(PAYLOAD), 'priority': 1})
        self.f.payloads[1] = PAYLOAD
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.f.target.exists())
        self.assertEqual(self.actions(), [])

    def test_encoding_variants_are_recovered(self):
        for source_name, expected_name in [('Don’t.mkv', 'Donâ__t.mkv'),
                                          ('End….mkv', 'Endâ_¦.mkv'),
                                          ('Ángel.mkv', 'Ã_ngel.mkv')]:
            with self.subTest(source=source_name), tempfile.TemporaryDirectory() as directory:
                self.f = Fixture(directory)
                self.f.entries[0]['name'] = 'Release/' + expected_name
                source = self.f.source(source_name)
                result = self.run_script('--apply')
                self.assertEqual(result.returncode, 0, self.output)
                self.assertTrue(os.path.samefile(source, self.f.target))
                self.assertIn('[NAME_VARIANT]', self.log)

    def test_encoding_candidates_with_distinct_inodes_are_rejected(self):
        self.f.entries[0]['name'] = 'Release/Ã_ngel.mkv'
        self.f.source('Ángel.mkv', folder='first')
        self.f.source('Ángel.mkv', folder='second')
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('[AMBIGUOUS_SOURCE]', self.log)
        self.assertFalse(self.f.target.exists())
        self.assertEqual(self.actions(), [])

    def test_multiple_paths_to_the_same_fallback_inode_are_allowed(self):
        self.f.entries[0]['name'] = 'Release/Ã_ngel.mkv'
        source = self.f.source('Ángel.mkv', folder='first')
        second = self.f.search / 'second' / 'Ángel.mkv'
        second.parent.mkdir()
        os.link(source, second)
        result = self.run_script('--apply')
        self.assertEqual(result.returncode, 0, self.output)
        self.assertTrue(os.path.samefile(source, self.f.target))

    def test_exact_name_takes_precedence_over_encoding_fallback(self):
        self.f.entries[0]['name'] = 'Release/Ã_ngel.mkv'
        self.f.source('Ángel.mkv', data=b'x' * len(PAYLOAD))
        exact = self.f.source('Ã_ngel.mkv', folder='exact')
        result = self.run_script('--apply')
        self.assertEqual(result.returncode, 0, self.output)
        self.assertTrue(os.path.samefile(exact, self.f.target))
        self.assertNotIn('[NAME_VARIANT]', self.log)

    def test_filename_alias_still_requires_exact_size(self):
        self.f.entries[0]['name'] = 'Release/Ã_ngel.mkv'
        self.f.source('Ángel.mkv', data=b'wrong size')
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.f.target.exists())
        self.assertEqual(self.actions(), [])

    def test_same_size_different_release_is_not_a_match(self):
        self.f.source('different-release.mkv')
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.f.target.exists())

    def test_symlink_source_is_not_used(self):
        outside = self.f.root / 'outside.mkv'
        outside.write_bytes(PAYLOAD)
        (self.f.search / 'episode.mkv').symlink_to(outside)
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.f.target.exists())
        self.assertEqual(self.actions(), [])

    def test_symlink_destination_parent_is_rejected(self):
        outside = self.f.root / 'outside'
        outside.mkdir()
        (self.f.save / 'Release').symlink_to(outside, target_is_directory=True)
        self.f.source()
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list(outside.iterdir()), [])
        self.assertEqual(self.actions(), [])

    def test_unsafe_relative_path_is_rejected(self):
        self.f.entries[0]['name'] = '../escape.mkv'
        self.f.source('escape.mkv')
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.f.root / 'escape.mkv').exists())
        self.assertEqual(self.actions(), [])

    def test_changed_file_list_aborts_after_stop(self):
        self.f.source()
        self.f.change_file_list = True
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.f.target.exists())
        self.assertEqual(self.actions(), ['stop'])
        self.assertTrue(self.f.stopped)

    def test_storage_change_during_scan_aborts(self):
        self.f.source()
        self.f.changed_storage = True
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.f.target.exists())
        self.assertEqual(self.actions(), [])

    def test_new_destination_is_never_overwritten(self):
        self.f.source()
        def introduce_file():
            self.f.target.parent.mkdir()
            self.f.target.write_bytes(b'another process wrote this')
        self.f.on_stop = introduce_file
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.f.target.read_bytes(), b'another process wrote this')
        self.assertEqual(self.actions(), ['stop'])

    def test_stop_api_failure_prevents_linking(self):
        self.f.source()
        self.f.fail_endpoint = 'torrents/stop'
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.f.target.exists())
        self.assertEqual(self.actions(), ['stop'])

    def test_unobserved_recheck_does_not_resume(self):
        self.f.source()
        self.f.observe_check = False
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.actions(), ['stop', 'recheck'])
        self.assertTrue(self.f.stopped)

    def test_unexpected_download_after_resume_is_stopped_again(self):
        self.f.source()
        self.f.start_state = 'downloading'
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.actions(), ['stop', 'recheck', 'start', 'stop'])
        self.assertTrue(self.f.stopped)

    def test_stale_empty_download_path_recovers_existing_final_files(self):
        self.f.active = self.f.download = self.f.root / 'absent-incomplete-mount'
        self.f.target.parent.mkdir()
        self.f.target.write_bytes(PAYLOAD)
        before = self.f.target.stat()
        result = self.run_script('--apply')
        self.assertEqual(result.returncode, 0, self.output)
        self.assertEqual(self.actions(), ['stop', 'setAutoManagement',
                                         'setDownloadPath', 'recheck', 'start'])
        self.assertFalse(self.f.auto_tmm)
        self.assertEqual(self.f.active, self.f.save)
        self.assertEqual(self.f.target.stat().st_ino, before.st_ino)
        self.assertFalse((self.f.root / 'absent-incomplete-mount').exists())

    def test_old_download_payload_blocks_automatic_path_merge(self):
        self.f.active = self.f.download = self.f.root / 'incomplete'
        old = self.f.active / self.f.entries[0]['name']
        old.parent.mkdir(parents=True)
        old.write_bytes(PAYLOAD)
        self.f.target.parent.mkdir()
        self.f.target.write_bytes(PAYLOAD)
        result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.actions(), [])
        self.assertTrue(self.f.auto_tmm)
        self.assertEqual(old.read_bytes(), PAYLOAD)

    def test_duplicate_repair_lock_rejects_second_process(self):
        self.f.source()
        with api_server(self.f) as url:
            key = hashlib.sha256((url + '/' + TORRENT_HASH).encode()).hexdigest()
            with (self.f.logs / ('repair-' + key + '.lock')).open('a') as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                result = self.run_script('--apply', url=url)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('already running', self.log)
        self.assertFalse(self.f.target.exists())
        self.assertEqual(self.actions(), [])

    def test_cross_filesystem_source_is_rejected(self):
        if not os.access('/dev/shm', os.W_OK):
            self.skipTest('No writable second filesystem')
        with tempfile.TemporaryDirectory(dir='/dev/shm') as source_root:
            if Path(source_root).stat().st_dev == self.f.save.stat().st_dev:
                self.skipTest('No separate device available')
            self.f.search = Path(source_root)
            self.f.source()
            result = self.run_script('--apply')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.f.target.exists())
        self.assertEqual(self.actions(), [])

    def test_v4_pause_resume_compatibility(self):
        self.f.version = 'v4.5.5'
        self.f.source()
        result = self.run_script('--apply')
        self.assertEqual(result.returncode, 0, self.output)
        self.assertEqual(self.actions(), ['pause', 'recheck', 'resume'])
        self.assertTrue(any(p.get('filter') == ['paused'] for _, _, p in self.f.calls))

    def test_help_runs_without_api_access(self):
        result = subprocess.run(['sh', str(SCRIPT), '--help'], capture_output=True,
                                text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('--apply', result.stdout)
        self.assertIn('dry run', result.stdout)


if __name__ == '__main__':
    unittest.main()
