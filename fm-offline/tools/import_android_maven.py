#!/usr/bin/env python3
"""Maintenance-only Maven material import using an isolated Gradle home.

Curl fetches the upstream repository paths requested by Gradle. The local HTTP
endpoint exists only for this import; normal SDK builds use sealed file repos.
"""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import hashlib
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import sys
import tarfile
import threading
from urllib.parse import unquote

from import_flutter import ROOT, digest
from gradle_distribution import seed_wrapper_cache
from package_sdk import SDK, copy, write_json
from android_maven import engine_repository

ORIGINS = {'google': 'https://dl.google.com/dl/android/maven2',
           'central': 'https://repo.maven.apache.org/maven2',
           'plugins': 'https://plugins.gradle.org/m2'}


class ImportServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, repository):
        self.repository = repository
        self.guard = threading.Lock()
        self.locks = {}
        self.missing = set()
        port_file = repository.parent / 'port.json'
        port = json.loads(port_file.read_text())['port'] if port_file.exists() else 0
        super().__init__(('127.0.0.1', port), ImportHandler)
        port_file.write_text(json.dumps({'port': self.server_port}) + '\n')


class ImportHandler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_HEAD(self):
        self.serve(False)

    def do_GET(self):
        self.serve(True)

    def serve(self, body):
        path = PurePosixPath(unquote(self.path).lstrip('/'))
        if '..' in path.parts or not path.parts or path.parts[0] != 'maven':
            self.send_error(404); return
        repository = 'google' if str(path).startswith(('maven/androidx/', 'maven/com/android/', 'maven/com/google/testing/')) else 'plugins' if str(path).startswith('maven/org/gradle/') else 'central'
        relative = '/'.join(path.parts[1:])
        if relative.startswith('io/flutter/'):
            self.send_error(404); return
        dest = self.server.repository / str(path)
        with self.server.guard:
            lock = self.server.locks.setdefault(str(path), threading.Lock())
        with lock:
            if not dest.is_file():
                dest.parent.mkdir(parents=True, exist_ok=True)
                part = dest.with_name(dest.name + '.part')
                url = ORIGINS[repository] + '/' + relative
                if str(path) in self.server.missing:
                    self.send_error(404); return
                print('Fetching', relative, flush=True)
                result = subprocess.run(['curl', '--location', '--silent', '--show-error',
                    '--connect-timeout', '15', '--max-time', '300', '--retry', '1',
                    '--output', str(part), '--write-out', '%{http_code}', url],
                    capture_output=True, text=True)
                if result.returncode != 0 or result.stdout != '200':
                    part.unlink(missing_ok=True)
                    if result.stdout == '404': self.server.missing.add(str(path))
                    print('Unavailable', relative, result.stdout, result.stderr[-200:], flush=True)
                    self.send_error(404 if result.stdout == '404' else 502); return
                part.replace(dest)
                record = {'url': url, 'path': str(path), 'bytes': dest.stat().st_size, 'sha256': digest(dest)}
                with self.server.guard:
                    with (self.server.repository.parent / 'downloads.jsonl').open('a') as log:
                        log.write(json.dumps(record) + '\n')
                print('Imported', str(path), record['bytes'], flush=True)
        self.send_response(200); self.send_header('Content-Length', str(dest.stat().st_size)); self.end_headers()
        if body:
            try:
                with dest.open('rb') as stream: shutil.copyfileobj(stream, self.wfile)
            except (BrokenPipeError, ConnectionResetError):
                pass



def seal(repository):
    downloads = repository.parent / 'downloads.jsonl'
    sources = {}
    for line in downloads.read_text().splitlines():
        entry = json.loads(line)
        # Earlier import iterations may have used a repository-specific prefix.
        name = 'maven/' + entry['path'].split('/', 1)[1]
        if (repository / name).is_file():
            sources[name] = entry['url']
    existing_lock = ROOT / 'required/android-maven.lock.json'
    if existing_lock.exists():
        from android_maven import verify_repository
        previous = json.loads(existing_lock.read_text())
        try:
            verify_repository(repository / 'maven', {n.removeprefix('maven/'): value for n, value in previous['files'].items()})
        except RuntimeError:
            pass
        else:
            previous_archive = ROOT / 'required' / previous['archive']
            if previous_archive.stat().st_size != previous['bytes'] or digest(previous_archive) != previous['sha256']:
                raise RuntimeError('Previously sealed Maven archive changed')
            print('Existing sealed Maven material is unchanged:', len(previous['files']), 'files', flush=True)
            return
    files = {}
    archive = ROOT / 'required/sources/android-maven.tar.gz'
    archive.parent.mkdir(parents=True, exist_ok=True)
    partial = archive.with_suffix('.gz.part')
    with tarfile.open(partial, 'w:gz') as package:
        for path in sorted((repository / 'maven').rglob('*')):
            if not path.is_file(): continue
            if path.is_symlink() or path.name.endswith('.part'):
                raise RuntimeError('Unfinished Maven import: ' + str(path))
            name = path.relative_to(repository).as_posix()
            if name not in sources:
                raise RuntimeError('Missing Maven download provenance: ' + name)
            for algorithm in ('sha1', 'sha256'):
                checksum = path.with_name(path.name + '.' + algorithm)
                if checksum.is_file():
                    expected = checksum.read_text().strip().split()[0].lower()
                    if hashlib.new(algorithm, path.read_bytes()).hexdigest() != expected:
                        raise RuntimeError('Upstream Maven checksum mismatch: ' + name)
            files[name] = {'bytes': path.stat().st_size, 'sha256': digest(path), 'url': sources[name]}
            package.add(path, arcname=name, recursive=False)
    partial.replace(archive)
    lock = {'schema': 1, 'archive': 'sources/android-maven.tar.gz',
            'bytes': archive.stat().st_size, 'sha256': digest(archive),
            'ordinary_build_network': False,
            'scope': 'Observed Flutter 3.44.9 Android arm64 Release template dependency closure',
            'engine_provider': 'build/artifacts/fm_android_release_arm64; excluded from input archive',
            'files': files}
    write_json(ROOT / 'required/android-maven.lock.json', lock)
    print('Sealed', len(files), 'Maven files:', archive.stat().st_size, 'bytes', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--fetch', action='store_true')
    parser.add_argument('--seal', action='store_true')
    parser.add_argument('--mirror', choices=('aliyun',))
    parser.add_argument('--task', default='help', choices=('help', 'assembleRelease', 'bundleRelease'))
    args = parser.parse_args()
    if args.seal:
        seal(ROOT / 'build/import/android-maven/repository')
        return
    if not args.fetch: parser.error('--fetch or --seal is required')
    if args.mirror == 'aliyun':
        ORIGINS['central'] = 'https://maven.aliyun.com/repository/central'
    from verify_sdk import environment
    env = environment()
    home = ROOT / 'build/import/android-gradle-home'
    seed_wrapper_cache(SDK, home)
    env['GRADLE_USER_HOME'] = str(home)
    repo = ROOT / 'build/import/android-maven/repository'
    repo.mkdir(parents=True, exist_ok=True)
    engine_repository(repo / 'engine', copy)
    server = ImportServer(repo)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    init = home / 'init.d/fm-repositories.gradle'
    copy(ROOT / 'tools/android_repositories.gradle', init)
    urls = {name: 'http://127.0.0.1:' + str(server.server_port) + '/maven' for name in ORIGINS}
    urls['engine'] = (repo / 'engine').as_uri()
    write_json(init.parent / 'fm-repositories.json', urls)
    app = ROOT / 'build/tests/end-to-end/fm_acceptance/android'
    log = ROOT / 'build/tests/gradle-offline' / ('maven-import-' + args.task + '.log')
    print('Import log:', log, flush=True)
    try:
        with log.open('w') as stream:
            result = subprocess.run([app / 'gradlew', args.task, '--no-daemon', '--console=plain',
                                     '--stacktrace', '-Dorg.gradle.internal.http.socketTimeout=360000',
                                     '-Dorg.gradle.internal.http.connectionTimeout=60000', '--max-workers=4', '-Ptarget-platform=android-arm64',
                                     '-Ptarget=' + str(app.parent / 'lib/main.dart')],
                                    cwd=app, env=env, stdout=stream, stderr=subprocess.STDOUT)
    finally:
        server.shutdown()
        # Never leave a dead localhost endpoint in a reusable Gradle home.
        init.unlink(missing_ok=True)
        (init.parent / 'fm-repositories.json').unlink(missing_ok=True)
    if result.returncode:
        print(log.read_text(errors='replace')[-6000:], flush=True)
    raise SystemExit(result.returncode)


if __name__ == '__main__':
    main()
