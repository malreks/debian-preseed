#!/usr/bin/env python3
"""Download all files from a BitTorrent magnet or torrent file.

Debian dependency: sudo apt install python3 aria2
Run as a regular user: python3 labwc-torrent-download.py
Supports BitTorrent v1 magnets and local .torrent files.
"""

import base64
import os
import re
import stat
import struct
import sys
import tempfile
import time
from pathlib import Path
from urllib.parse import unquote_plus, urlsplit


ARIA2 = Path('/usr/bin/aria2c')
HEX_HASH = re.compile(r'[0-9a-fA-F]{40}\Z')
BASE32_HASH = re.compile(r'[A-Za-z2-7]{32}\Z')
MAX_TORRENT_BYTES = 16 * 1024 * 1024


def normalize_magnet(raw: str) -> str:
    """Validate the v1 info hash, retain trackers, and remove file selection."""
    raw = raw.strip()
    if not raw:
        raise ValueError('Enter a magnet link.')
    if len(raw) > 65536:
        raise ValueError('Magnet link is too long.')
    if any(ord(char) < 32 or ord(char) == 127 for char in raw):
        raise ValueError('Magnet link contains a control character.')
    if re.search(r'%(?![0-9a-fA-F]{2})', raw):
        raise ValueError('Magnet link contains an invalid percent escape.')

    uri = urlsplit(raw)
    if uri.scheme != 'magnet' or uri.netloc or uri.path or '#' in raw or not uri.query:
        raise ValueError('Expected a link beginning with magnet:?xt=urn:btih:')

    hashes = set()
    other_fields = []
    v2_present = False
    for field in uri.query.split('&'):
        key, separator, value = field.partition('=')
        name = unquote_plus(key).lower()
        if name == 'xt' and separator:
            topic = unquote_plus(value)
            if topic.lower().startswith('urn:btih:'):
                info_hash = topic[9:]
                if HEX_HASH.fullmatch(info_hash):
                    hashes.add(info_hash.lower())
                elif BASE32_HASH.fullmatch(info_hash):
                    hashes.add(base64.b32decode(info_hash.upper()).hex())
                else:
                    raise ValueError('Invalid BitTorrent v1 info hash.')
            elif topic.lower().startswith('urn:btmh:'):
                v2_present = True
        elif name not in ('xt', 'so') and field:
            # Keep the original encoding of trackers and other parameters.
            other_fields.append(field)

    if not hashes:
        if v2_present:
            raise ValueError('BitTorrent v2-only magnets are not supported by aria2.')
        raise ValueError('Missing BitTorrent v1 info hash (urn:btih:).')
    if len(hashes) != 1:
        raise ValueError('Magnet link contains conflicting BitTorrent v1 hashes.')

    # Put a single canonical v1 topic first; download every file, including when
    # a copied magnet contains a selective-download (so) parameter.
    return '&'.join(['magnet:?xt=urn:btih:' + hashes.pop(), *other_fields])


def normalize_torrent_path(raw: str) -> Path:
    """Validate a local torrent file without following a replaceable leaf."""
    candidate = Path(raw).expanduser()
    if not candidate.is_absolute():
        candidate = Path.cwd() / candidate
    try:
        metadata = candidate.lstat()
    except OSError as exc:
        raise ValueError(f'torrent file is unavailable: {exc}') from exc
    if stat.S_ISLNK(metadata.st_mode) or not stat.S_ISREG(metadata.st_mode):
        raise ValueError('torrent input must be a regular file, not a symlink')
    if metadata.st_size > MAX_TORRENT_BYTES:
        raise ValueError(f'torrent file exceeds {MAX_TORRENT_BYTES} bytes')
    if metadata.st_mode & 0o022:
        raise ValueError('torrent file must not be group- or world-writable')
    if candidate.suffix.lower() != '.torrent':
        raise ValueError('torrent file must have a .torrent suffix')
    try:
        resolved = candidate.resolve(strict=True)
    except OSError as exc:
        raise ValueError(f'torrent file cannot be resolved: {exc}') from exc
    if not os.access(resolved, os.R_OK):
        raise ValueError('torrent file is not readable')
    return resolved


def normalize_source(raw: str) -> str | Path:
    """Accept either a validated magnet URI or a local torrent path."""
    raw = raw.strip()
    if raw.lower().startswith('magnet:'):
        return normalize_magnet(raw)
    if not raw:
        raise ValueError('Enter a magnet link or a .torrent file path.')
    return normalize_torrent_path(raw)


def prepare_dht_cache() -> Path:
    """Initialize a private, persistent aria2 DHT cache without clobbering files."""
    cache_home = Path(os.environ.get('XDG_CACHE_HOME', ''))
    if not cache_home.is_absolute():
        cache_home = Path.home() / '.cache'
    directory = cache_home / 'magnet-download'
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = directory.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid()
            or info.st_mode & 0o022):
        raise OSError(f'Unsafe cache directory: {directory}')

    path = directory / 'dht.dat'
    # aria2 DHT file format v3: 56-byte header and zero 56-byte node records.
    # See upstream technical notes and DHTRoutingTableSerializer.cc.
    header = struct.pack('!8sQ8x20s4xI4x', bytes.fromhex('a1a2020000000003'),
                         int(time.time()), os.urandom(20), 0)
    if not os.path.lexists(path):
        # Publish the complete file atomically; never overwrite an existing one.
        with tempfile.NamedTemporaryFile(dir=directory, prefix='.dht-',
                                         delete=False) as stream:
            temporary = Path(stream.name)
            try:
                stream.write(header)
                stream.flush()
                os.fsync(stream.fileno())
                try:
                    os.link(temporary, path)
                except FileExistsError:
                    pass  # Another invocation initialized the cache first.
            finally:
                temporary.unlink()

    # Refuse symlinks, special files and malformed caches; preserve existing data.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                or info.st_mode & 0o022):
            raise OSError(f'Unsafe DHT cache file: {path}')
        data = stream.read(56)
        valid = (len(data) == 56
                 and data[:8] in (bytes.fromhex('a1a2020000000002'),
                                  bytes.fromhex('a1a2020000000003'))
                 and info.st_size == 56 + 56 * int.from_bytes(data[48:52], 'big'))
        if not valid:
            raise OSError(f'Invalid DHT cache: {path}. Move it aside and rerun.')
    if not os.access(directory, os.W_OK | os.X_OK):
        raise OSError(f'DHT cache directory is not writable: {directory}')
    return path


def build_command(source: str | Path, destination: Path, dht_cache: Path) -> list[str]:
    command = [
        str(ARIA2),
        '--no-conf=true',            # Do not inherit arbitrary aria2.conf settings.
        '--enable-rpc=false',        # No remote control service.
        '--dir=' + str(destination),
        '--check-integrity=true',    # Verify and reuse valid existing pieces.
        '--bt-hash-check-seed=false',
        '--seed-time=0',             # Stop seeding when the download completes.
        '--enable-dht=true',
        '--dht-file-path=' + str(dht_cache),
        '--enable-peer-exchange=true',
        '--bt-enable-lpd=false',
        '--summary-interval=10',
    ]
    if isinstance(source, Path):
        command.append('--torrent-file=' + str(source))
    else:
        command.append(source)
    return command


def main() -> int:
    if not ARIA2.is_file() or not os.access(ARIA2, os.X_OK):
        print('Error: aria2c is not installed. Run: sudo apt install aria2', file=sys.stderr)
        return 127

    try:
        destination = Path.cwd()
    except OSError as exc:
        print(f'Error: cannot determine the current directory: {exc}', file=sys.stderr)
        return 1
    if not os.access(destination, os.W_OK | os.X_OK):
        print('Error: the current directory is not writable.', file=sys.stderr)
        return 1

    try:
        print(f'Download directory: {str(destination)!r}')
        print('Use a dedicated directory: matching existing files may be modified.')
        if os.geteuid() == 0:
            print('Warning: run as a regular user rather than root.', file=sys.stderr)
        while True:
            raw = input('Paste magnet link or .torrent path (or q to quit): ').strip()
            if raw.lower() == 'q':
                return 0
            try:
                source = normalize_source(raw)
            except ValueError as exc:
                print(f'Invalid torrent input: {exc}', file=sys.stderr)
                continue
            break
    except EOFError:
        print('\nNo magnet link supplied.', file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print('\nCancelled.', file=sys.stderr)
        return 130

    try:
        dht_cache = prepare_dht_cache()
    except OSError as exc:
        print(f'Error: could not prepare DHT cache: {exc}', file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print('\nCancelled.', file=sys.stderr)
        return 130

    print('Starting download. Press Ctrl+C to stop; rerun in this directory to resume.', flush=True)
    # Replace this Python process with aria2. It handles SIGINT/SIGTERM itself,
    # retains its resume data, and returns its original exit status. No shell
    # is invoked, so URI metacharacters cannot become shell commands.
    # Python ignores SIGPIPE by default; restore the normal disposition for exec.
    import signal
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    try:
        os.execv(str(ARIA2), build_command(source, destination, dht_cache))
    except OSError as exc:
        print(f'Error: could not start aria2c: {exc}', file=sys.stderr)
        return 126


if __name__ == '__main__':
    sys.exit(main())
