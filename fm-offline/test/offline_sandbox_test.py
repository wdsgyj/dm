"""Verify Gradle IPC is available while external TCP/UDP stays denied."""

from pathlib import Path
import subprocess
import sys
import unittest


class OfflineSandboxTest(unittest.TestCase):
    @unittest.skipUnless(sys.platform == 'darwin', 'macOS sandbox-exec profile')
    def test_loopback_ipc_and_external_egress_denial(self):
        profile = Path(__file__).resolve().parents[1] / 'tools/offline.sb'
        probe = '''
import socket, errno, tempfile, os
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as a, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as b:
    a.bind(('0.0.0.0', 0))
    a.settimeout(2)
    b.sendto(b'ok', ('127.0.0.1', a.getsockname()[1]))
    assert a.recvfrom(2)[0] == b'ok'
with socket.socket() as server, socket.socket() as client:
    server.bind(('127.0.0.1', 0))
    server.listen()
    client.connect(server.getsockname())
    peer, _ = server.accept()
    peer.close()
with tempfile.TemporaryDirectory() as temporary:
    path = os.path.join(temporary, 'ipc.sock')
    with socket.socket(socket.AF_UNIX) as server, socket.socket(socket.AF_UNIX) as client:
        server.bind(path)
        server.listen()
        client.connect(path)
        peer, _ = server.accept()
        client.sendall(b'ok')
        assert peer.recv(2) == b'ok'
        peer.close()
with socket.socket() as external:
    external.settimeout(2)
    assert external.connect_ex(('1.1.1.1', 443)) == errno.EPERM
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as external:
    try:
        external.sendto(b'offline-probe', ('1.1.1.1', 53))
    except OSError as error:
        assert error.errno == errno.EPERM
    else:
        raise AssertionError('External UDP unexpectedly permitted')
'''
        result = subprocess.run(['/usr/bin/sandbox-exec', '-f', str(profile), sys.executable,
                                 '-B', '-c', probe], capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == '__main__':
    unittest.main()
