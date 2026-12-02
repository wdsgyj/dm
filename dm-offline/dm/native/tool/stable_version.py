"""Optional stable-channel discovery; never change the locked build inputs."""
import json
from pathlib import Path
import re
import subprocess
import sys
from urllib.request import Request, urlopen

VERSION_URL = 'https://storage.googleapis.com/dart-archive/channels/stable/release/latest/VERSION'
MAX_RESPONSE = 16384
CHECK_TIMEOUT = 6


def version_tuple(value):
    if not isinstance(value, str) or not re.fullmatch(r'(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)', value):
        raise ValueError('无效的稳定版本号')
    return tuple(map(int, value.split('.')))


def release_metadata(value):
    if not isinstance(value, dict):
        raise ValueError('无效的稳定通道响应')
    version_tuple(value.get('version'))
    revision = value.get('revision')
    if not isinstance(revision, str) or not re.fullmatch(r'[0-9a-f]{40}', revision):
        raise ValueError('无效的 Dart 源码提交')
    return {'version': value['version'], 'revision': revision}


def fetch_latest():
    # urllib honors the host's standard proxy settings, including HTTPS_PROXY
    # and NO_PROXY. The parent process bounds total time, including DNS/read.
    request = Request(VERSION_URL, headers={'Accept': 'application/json'})
    with urlopen(request, timeout=3) as response:
        data = response.read(MAX_RESPONSE + 1)
    if len(data) > MAX_RESPONSE:
        raise ValueError('稳定通道响应过大')
    return release_metadata(json.loads(data))


def latest_release():
    result = subprocess.run([sys.executable, '-B', str(Path(__file__).resolve()), '--fetch'],
                            capture_output=True, text=True, timeout=CHECK_TIMEOUT, check=True)
    return release_metadata(json.loads(result.stdout))


def check(root, *, skip=False):
    """Return (locked, newer) or None; remote lookup failure is non-fatal."""
    if skip:
        print('已跳过 Dart SDK 源码稳定版检查；使用工程锁定版本。', flush=True)
        return None
    try:
        locked = json.loads((Path(root) / 'required/metadata/upstream.json').read_text())['dart']
        current = version_tuple(locked['version'])
        commit = locked['commit']
        if not isinstance(commit, str) or not re.fullmatch(r'[0-9a-f]{40}', commit):
            raise ValueError('无效的锁定源码提交')
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise RuntimeError('无法读取工程锁定的 Dart SDK 版本：required/metadata/upstream.json') from error
    print(f"当前锁定 Dart SDK 源码：{locked['version']} ({commit})；正在检查官方最新稳定版……", flush=True)
    try:
        latest = latest_release()
    except (OSError, ValueError, subprocess.SubprocessError):
        # Do not echo network exceptions: proxy URLs may contain credentials.
        print('无法获取最新稳定版（网络不可用、超时或响应无效）；继续使用锁定版本。'
              '可设置 HTTPS_PROXY，或使用 --skip-version-check 跳过检查。', flush=True)
        return None
    if version_tuple(latest['version']) <= current:
        print(f"官方稳定版源码：{latest['version']} ({latest['revision']})；当前工程无需升级。", flush=True)
        return None
    print(f"发现 Dart SDK 源码新稳定版：{locked['version']} → {latest['version']} "
          f"({latest['revision']})。", flush=True)
    print('本次仅提示；不会自动升级，构建仍使用工程锁定的源码、依赖和补丁。', flush=True)
    return locked, latest


if __name__ == '__main__':
    if sys.argv[1:] != ['--fetch']:
        sys.exit(64)
    try:
        print(json.dumps(fetch_latest()))
    except (OSError, ValueError):
        sys.exit(1)
