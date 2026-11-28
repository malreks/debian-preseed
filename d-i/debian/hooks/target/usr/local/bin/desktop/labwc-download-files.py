#!/usr/bin/env python3
"""Download one or more HTTP(S) files safely and resumably.

The interactive mode asks for one URL per line and a destination directory.
Press Enter on an empty URL line to finish the list.  Press Enter at the
destination prompt to use the current directory.

The downloader keeps incomplete transfers as ``<filename>.part`` files and
uses HTTP Range requests to resume them when the server supports ranges.  It
does not overwrite an existing destination file.  A small JSON state file
maps URL hashes to target names so repeated runs remain idempotent even when
several URLs have the same basename.

Only HTTP and HTTPS are accepted.  TLS certificate verification remains
enabled through Python's default HTTPS context.

Example URL with an encoded filename and signed query parameters::

    https://stor3.mochaprox.li/hXCVycKcF9rYLxEBAQ3je/%5BTelegram%20PlayStation%20Pulse%5D%20Grand%20Theft%20Auto%20VI%20PPSA38500%20v01.002.001.pkg?token=...&expires=1795884436
"""

from __future__ import annotations

import argparse
import email.message
import email.utils
import errno
import fcntl
import hashlib
import http.client
import json
import logging
import math
import os
import random
import re
import shutil
import signal
import socket
import sys
import threading
import time
import unicodedata
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterator, Mapping, Sequence
from urllib.error import HTTPError, URLError
from urllib.parse import quote, unquote, urlsplit, urlunsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener


LOGGER = logging.getLogger("url-file-downloader")
USER_AGENT = "url-file-downloader/1.0"
CHUNK_SIZE = 1024 * 1024
DEFAULT_TIMEOUT = 60.0
DEFAULT_ATTEMPTS = 6
DEFAULT_RETRY_BASE = 5.0
MAX_REDIRECTS = 10
STATE_FILENAME = ".url-file-downloader-state.json"
LOCK_FILENAME = ".url-file-downloader.lock"
URL_HASH_LENGTH = 64
URL_SCHEMES = {"http", "https"}
TRANSIENT_HTTP_STATUSES = {408, 425, 429, 500, 502, 503, 504, 522, 524}
UNSAFE_FILENAME_CHARS = re.compile(r"[\x00-\x1f\x7f]")


class DownloadError(RuntimeError):
    """A non-successful download that can be shown to the user."""


class RetryableDownloadError(DownloadError):
    """A transfer failed after receiving a response or partial data."""


class DestinationExistsError(DownloadError):
    """The destination appeared or already exists and must not be replaced."""


class InterruptedDownload(DownloadError):
    """The process received a termination signal."""


class SafeRedirectHandler(HTTPRedirectHandler):
    """Follow HTTP(S) redirects while refusing protocol changes."""

    max_redirections = MAX_REDIRECTS

    def redirect_request(self, req: Request, fp: Any, code: int, msg: str, headers: Any, newurl: str) -> Request | None:
        parts = urlsplit(newurl)
        if parts.scheme.lower() not in URL_SCHEMES:
            raise DownloadError(f"Refusing redirect to unsupported URL scheme: {parts.scheme or '<none>'}")
        return super().redirect_request(req, fp, code, msg, headers, normalize_url(newurl))


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def human_bytes(value: int | float) -> str:
    amount = float(max(value, 0))
    units = ("B", "KiB", "MiB", "GiB", "TiB", "PiB")
    for unit in units:
        if amount < 1024 or unit == units[-1]:
            if unit == "B":
                return f"{int(amount)} {unit}"
            return f"{amount:.1f} {unit}"
        amount /= 1024
    return f"{amount:.1f} PiB"


def format_duration(seconds: float | None) -> str:
    if seconds is None or seconds < 0 or not math.isfinite(seconds):
        return "--:--"
    total = int(seconds)
    hours, remainder = divmod(total, 3600)
    minutes, seconds_value = divmod(remainder, 60)
    if hours:
        return f"{hours:d}:{minutes:02d}:{seconds_value:02d}"
    return f"{minutes:02d}:{seconds_value:02d}"


def safe_filename(value: str, fallback: str = "download", max_length: int = 240) -> str:
    """Convert untrusted URL/header text into one safe path component."""

    normalized = unicodedata.normalize("NFKC", str(value))
    normalized = UNSAFE_FILENAME_CHARS.sub("_", normalized)
    normalized = normalized.replace("/", "_").replace("\\", "_")
    normalized = normalized.strip().strip(".")
    normalized = re.sub(r"\s+", " ", normalized)
    if not normalized or normalized in {".", ".."}:
        normalized = fallback
    if normalized.upper().split(".", 1)[0] in {
        "CON",
        "PRN",
        "AUX",
        "NUL",
        "COM1",
        "COM2",
        "COM3",
        "COM4",
        "LPT1",
        "LPT2",
        "LPT3",
    }:
        normalized = f"_{normalized}"
    return normalized[:max_length].rstrip(".") or fallback


def normalize_url(raw: str) -> str:
    """Validate and minimally quote URL whitespace without double-encoding it."""

    value = raw.strip()
    parts = urlsplit(value)
    scheme = parts.scheme.lower()
    if scheme not in URL_SCHEMES or not parts.netloc:
        raise DownloadError("URL must include an HTTP or HTTPS scheme and a host.")
    # Keep existing percent escapes, brackets, and query separators intact.
    path = quote(parts.path, safe="/%:@!$&'()*+,;=[]~.-")
    query = quote(parts.query, safe="=&%:@!$'()*+,;/?~.-")
    fragment = quote(parts.fragment, safe="%:@!$&'()*+,;=/?~.-")
    return urlunsplit((scheme, parts.netloc, path, query, fragment))


def redacted_url(url: str) -> str:
    """Hide query values such as bearer tokens in logs and manifests."""

    parts = urlsplit(url)
    if not parts.query:
        return url
    keys: list[str] = []
    for item in parts.query.split("&"):
        key = item.split("=", 1)[0]
        keys.append(f"{key}=<redacted>" if key else "<redacted>")
    return urlunsplit((parts.scheme, parts.netloc, parts.path, "&".join(keys), parts.fragment))


def url_key(url: str) -> str:
    return hashlib.sha256(url.encode("utf-8")).hexdigest()


def filename_from_content_disposition(value: str | None) -> str | None:
    if not value:
        return None
    try:
        message = email.message.Message()
        message["Content-Disposition"] = value
        filename = message.get_filename()
    except (TypeError, ValueError):
        return None
    if not filename:
        return None
    return safe_filename(filename)


def filename_from_url(url: str) -> str:
    parts = urlsplit(url)
    path_name = safe_filename(unquote(Path(parts.path).name), fallback="")
    if path_name:
        return path_name
    # Some download services put the filename in a query parameter.
    for key_value in parts.query.split("&"):
        key, separator, value = key_value.partition("=")
        if separator and key.lower() in {"filename", "file", "name", "download"}:
            candidate = safe_filename(unquote(value), fallback="")
            if candidate:
                return candidate
    return f"download-{url_key(url)[:12]}"


def add_suffix(filename: str, index: int) -> str:
    path = Path(filename)
    if path.suffix:
        return f"{path.stem} ({index}){path.suffix}"
    return f"{filename} ({index})"


def path_exists(path: Path) -> bool:
    return path.exists() or path.is_symlink()


def target_within_directory(root: Path, relative: str) -> Path:
    root_resolved = root.resolve()
    candidate = (root_resolved / relative).resolve()
    try:
        candidate.relative_to(root_resolved)
    except ValueError as exc:
        raise DownloadError("State file contains a destination outside the download directory.") from exc
    return candidate


def parse_content_range(value: str | None) -> tuple[int | None, int | None, int | None]:
    """Return start, end, total from a bytes Content-Range value."""

    if not value:
        return None, None, None
    match = re.fullmatch(r"\s*bytes\s+(\d+)-(\d+)/(\d+|\*)\s*", value, re.IGNORECASE)
    if not match:
        unsatisfied = re.fullmatch(r"\s*bytes\s+\*/(\d+)\s*", value, re.IGNORECASE)
        if unsatisfied:
            return None, None, int(unsatisfied.group(1))
        return None, None, None
    total = None if match.group(3) == "*" else int(match.group(3))
    return int(match.group(1)), int(match.group(2)), total


def retry_after_seconds(headers: Any) -> float | None:
    value = headers.get("Retry-After") if headers else None
    if not value:
        return None
    try:
        return max(float(value), 0.0)
    except (TypeError, ValueError):
        try:
            parsed = email.utils.parsedate_to_datetime(value)
            return max((parsed - datetime.now(parsed.tzinfo)).total_seconds(), 0.0)
        except (TypeError, ValueError, OverflowError):
            return None


def response_status(response: Any) -> int:
    value = getattr(response, "status", None)
    if value is None:
        value = response.getcode()
    return int(value)


def print_disk_space(destination: Path) -> None:
    try:
        usage = shutil.disk_usage(destination)
    except OSError as exc:
        print(f"Warning: unable to report free disk space: {exc}", file=sys.stderr)
        return
    print(f"Available disk space: {human_bytes(usage.free)}")


class StateStore:
    """Small atomically-written state index for resumable, idempotent runs."""

    def __init__(self, path: Path) -> None:
        self.path = path
        self._lock = threading.Lock()
        self.data: dict[str, Any] = {"version": 1, "downloads": {}}
        self._load()

    def _load(self) -> None:
        if not self.path.exists():
            return
        try:
            with self.path.open("r", encoding="utf-8") as stream:
                value = json.load(stream)
            if isinstance(value, Mapping) and isinstance(value.get("downloads"), Mapping):
                self.data = {"version": 1, "downloads": dict(value["downloads"])}
        except (OSError, json.JSONDecodeError) as exc:
            LOGGER.warning("Could not read %s. A new state index will be built: %s", self.path, exc)

    def get(self, key: str) -> dict[str, Any] | None:
        with self._lock:
            record = self.data["downloads"].get(key)
            return dict(record) if isinstance(record, Mapping) else None

    def update(self, key: str, **fields: Any) -> None:
        with self._lock:
            current = self.data["downloads"].setdefault(key, {})
            if not isinstance(current, dict):
                current = {}
                self.data["downloads"][key] = current
            current.update(fields)
            current["updated_at"] = utc_now()
            self._write_locked()

    def _write_locked(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        temp = self.path.with_name(f".{self.path.name}.tmp-{os.getpid()}-{threading.get_ident()}")
        try:
            with temp.open("w", encoding="utf-8") as stream:
                os.chmod(temp, 0o600)
                json.dump(self.data, stream, ensure_ascii=False, indent=2, sort_keys=True)
                stream.write("\n")
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(temp, self.path)
        finally:
            temp.unlink(missing_ok=True)


@contextmanager
def destination_lock(destination: Path) -> Iterator[None]:
    """Serialize cooperating downloader processes in the same directory."""

    lock_path = destination / LOCK_FILENAME
    try:
        descriptor = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o600)
    except OSError as exc:
        raise DownloadError(f"Cannot create destination lock {lock_path}: {exc}") from exc
    try:
        with os.fdopen(descriptor, "r+") as lock_stream:
            try:
                fcntl.flock(lock_stream.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise DownloadError("Another downloader is already using this destination directory.") from exc
            try:
                yield
            finally:
                fcntl.flock(lock_stream.fileno(), fcntl.LOCK_UN)
    except OSError as exc:
        if isinstance(exc, DownloadError):
            raise
        raise DownloadError(f"Unable to lock destination directory: {exc}") from exc


@dataclass
class DownloadJob:
    url: str
    key: str
    target: Path
    partial: Path
    state: StateStore
    timeout: float
    attempts: int
    retry_base: float
    opener: Any
    output_lock: threading.Lock


class ProgressReporter:
    def __init__(self, label: str, initial: int, total: int | None, output_lock: threading.Lock) -> None:
        self.label = label
        self.initial = initial
        self.total = total
        self.output_lock = output_lock
        self.started = time.monotonic()
        self.last_printed = 0.0
        self.last_bytes = initial
        self.last_speed_time = self.started
        self.speed = 0.0
        self.is_tty = sys.stderr.isatty()

    def update(self, current: int, force: bool = False) -> None:
        now = time.monotonic()
        elapsed = now - self.last_speed_time
        if elapsed >= 0.5:
            self.speed = max((current - self.last_bytes) / elapsed, 0.0)
            self.last_bytes = current
            self.last_speed_time = now
        if not force and now - self.last_printed < 0.5:
            return
        self.last_printed = now
        total_text = human_bytes(self.total) if self.total is not None else "unknown"
        eta = None
        if self.total is not None and self.speed > 0:
            eta = max((self.total - current) / self.speed, 0.0)
        text = f"{self.label}: {human_bytes(current)} / {total_text}"
        if self.total:
            text += f" ({min(current / self.total * 100.0, 100.0):5.1f}%)"
        text += f" at {human_bytes(self.speed)}/s ETA {format_duration(eta)}"
        with self.output_lock:
            if self.is_tty:
                print(f"\r{text:<120}", end="", file=sys.stderr, flush=True)
            else:
                print(text, file=sys.stderr, flush=True)

    def finish(self, current: int) -> None:
        self.update(current, force=True)
        if self.is_tty:
            with self.output_lock:
                print(file=sys.stderr)


def allocate_target(destination: Path, base_name: str, reserved: set[str]) -> Path:
    """Choose a non-overwriting target, accounting for existing partial files."""

    name = safe_filename(base_name)
    index = 0
    while True:
        candidate_name = name if index == 0 else add_suffix(name, index)
        candidate = destination / candidate_name
        relative = candidate.name
        partial = candidate.with_name(f"{candidate.name}.part")
        if relative not in reserved and not path_exists(candidate):
            # An existing partial is intentionally reusable when the final
            # destination is absent. It is what makes interrupted runs resume.
            reserved.add(relative)
            return candidate
        if relative not in reserved and path_exists(partial) and not path_exists(candidate):
            reserved.add(relative)
            return candidate
        index += 1
        if index > 100000:
            raise DownloadError(f"Could not allocate a unique filename for {base_name!r}.")


def prepare_jobs(
    urls: Sequence[str],
    destination: Path,
    state: StateStore,
    timeout: float,
    attempts: int,
    retry_base: float,
    opener: Any,
    output_lock: threading.Lock,
) -> tuple[list[DownloadJob], int]:
    jobs: list[DownloadJob] = []
    reserved: set[str] = set()
    seen_keys: set[str] = set()
    already_complete = 0
    for raw_url in urls:
        url = normalize_url(raw_url)
        key = url_key(url)
        if key in seen_keys:
            print(f"Duplicate URL, skipping: {redacted_url(url)}")
            continue
        seen_keys.add(key)
        record = state.get(key)
        target: Path
        if record and isinstance(record.get("target"), str):
            target = target_within_directory(destination, record["target"])
            reserved.add(target.name)
        else:
            target = allocate_target(destination, filename_from_url(url), reserved)
            state.update(key, target=target.name, status="queued", url_sha256=key)
        partial = target.with_name(f"{target.name}.part")
        if record and record.get("status") == "complete" and path_exists(target):
            already_complete += 1
            print(f"Already complete, skipping: {target}")
            continue
        if path_exists(target):
            raise DestinationExistsError(
                f"Destination already exists and is not marked complete: {target}"
            )
        jobs.append(DownloadJob(url, key, target, partial, state, timeout, attempts, retry_base, opener, output_lock))
    return jobs, already_complete


def is_retryable_exception(exc: BaseException) -> bool:
    if isinstance(exc, RetryableDownloadError):
        return True
    if isinstance(exc, HTTPError):
        return exc.code in TRANSIENT_HTTP_STATUSES
    if isinstance(exc, (URLError, TimeoutError, socket.timeout, ConnectionError, OSError)):
        return True
    return False


def request_headers(offset: int, record: Mapping[str, Any] | None) -> dict[str, str]:
    headers = {
        "Accept-Encoding": "identity",
        "User-Agent": USER_AGENT,
        "Accept": "*/*",
    }
    if offset > 0:
        headers["Range"] = f"bytes={offset}-"
        if record:
            validator = record.get("etag") or record.get("last_modified")
            if isinstance(validator, str) and validator:
                headers["If-Range"] = validator
    return headers


def download_response(job: DownloadJob, response: Any, offset: int) -> tuple[int, int | None]:
    status = response_status(response)
    headers = response.headers
    range_start, _, range_total = parse_content_range(headers.get("Content-Range"))
    if offset > 0 and status == 206:
        if range_start != offset:
            raise RetryableDownloadError(
                f"Server returned an invalid resume range. Expected {offset}, received {range_start}."
            )
        write_mode = "ab"
        start = offset
    elif offset > 0 and status == 200:
        with job.output_lock:
            print(f"{job.target.name}: server ignored resume request; restarting from byte 0", file=sys.stderr)
        write_mode = "wb"
        start = 0
    elif status == 206:
        if range_start not in {None, 0}:
            raise RetryableDownloadError(
                f"Server returned an invalid initial content range starting at {range_start}."
            )
        write_mode = "wb"
        start = 0
    elif status in {200, 206}:
        write_mode = "wb"
        start = 0
    else:
        raise DownloadError(f"Unexpected HTTP status {status} for {job.url}")

    content_length: int | None
    try:
        content_length = int(headers.get("Content-Length")) if headers.get("Content-Length") else None
    except ValueError:
        content_length = None
    total = range_total if status == 206 and range_total is not None else (
        start + content_length if content_length is not None else None
    )
    if write_mode == "wb":
        start = 0
    reporter = ProgressReporter(job.target.name, start, total, job.output_lock)
    received = start
    with job.partial.open(write_mode) as output:
        while True:
            try:
                chunk = response.read(CHUNK_SIZE)
            except http.client.IncompleteRead as exc:
                raise RetryableDownloadError(
                    f"Connection interrupted after {human_bytes(received)}: {exc}"
                ) from exc
            except (OSError, TimeoutError, socket.timeout) as exc:
                raise RetryableDownloadError(f"Connection interrupted after {human_bytes(received)}: {exc}") from exc
            if not chunk:
                break
            output.write(chunk)
            received += len(chunk)
            reporter.update(received)
        output.flush()
        os.fsync(output.fileno())
    reporter.finish(received)
    if total is not None and received != total:
        raise RetryableDownloadError(
            f"Incomplete response. Expected {total} bytes, received {received} bytes."
        )
    return received, total


def adopt_content_disposition_name(job: DownloadJob, headers: Any, offset: int) -> None:
    """Use a server-provided filename when the URL has no useful basename."""

    if offset != 0 or path_exists(job.partial):
        return
    target_stem = Path(job.target.name).stem.lower()
    generic_name = target_stem in {"download", "file", "index", "default"} or bool(
        re.fullmatch(r"download-[0-9a-f]{12}", target_stem)
    )
    if not generic_name and Path(job.target.name).suffix:
        return
    filename = filename_from_content_disposition(headers.get("Content-Disposition"))
    if not filename:
        return
    candidate = job.target.with_name(filename)
    candidate_partial = candidate.with_name(f"{candidate.name}.part")
    if path_exists(candidate) or path_exists(candidate_partial):
        return
    job.target = candidate
    job.partial = candidate_partial
    job.state.update(
        job.key,
        target=candidate.name,
        filename_source="content-disposition",
    )


def finalize_without_transfer(job: DownloadJob, total: int) -> int:
    if job.partial.stat().st_size != total:
        raise DownloadError(
            f"Server reported a complete range at {total} bytes, but the partial file is {job.partial.stat().st_size} bytes."
        )
    finalize_file(job.partial, job.target)
    job.state.update(job.key, status="complete", size=total)
    return total


def finalize_file(partial: Path, target: Path) -> None:
    if path_exists(target):
        raise DestinationExistsError(f"Destination appeared during transfer: {target}")
    try:
        # Both files are in the same directory. A hard-link then unlink gives
        # an atomic, non-overwriting commit on normal Debian filesystems.
        os.link(partial, target)
        try:
            partial.unlink()
        except OSError as exc:
            LOGGER.warning("Committed %s but could not remove its partial file: %s", target, exc)
        return
    except FileExistsError as exc:
        raise DestinationExistsError(f"Destination appeared during transfer: {target}") from exc
    except OSError as exc:
        if exc.errno not in {errno.EOPNOTSUPP, errno.EXDEV, errno.EINVAL, errno.ENOSYS}:
            raise DownloadError(f"Unable to commit {target}: {exc}") from exc

    # Fallback for filesystems without hard-link support. O_EXCL still
    # prevents overwriting, although this fallback is not as atomic as link().
    try:
        descriptor = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError as exc:
        raise DestinationExistsError(f"Destination appeared during transfer: {target}") from exc
    try:
        with os.fdopen(descriptor, "wb") as output, partial.open("rb") as source:
            shutil.copyfileobj(source, output, CHUNK_SIZE)
            output.flush()
            os.fsync(output.fileno())
        partial.unlink()
    except Exception:
        try:
            target.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def download_one(job: DownloadJob) -> tuple[str, int, str]:
    """Download one job and return target, byte count, and outcome."""

    record = job.state.get(job.key)
    for attempt in range(1, job.attempts + 1):
        if isinstance(record, Mapping) and record.get("status") == "complete" and path_exists(job.target):
            return "skipped", job.target.stat().st_size, str(job.target)
        offset = job.partial.stat().st_size if path_exists(job.partial) else 0
        response: Any | None = None
        try:
            request = Request(job.url, headers=request_headers(offset, record), method="GET")
            response = job.opener.open(request, timeout=job.timeout)
            status = response_status(response)
            headers = response.headers
            if status == 416 and offset > 0:
                _, _, total = parse_content_range(headers.get("Content-Range"))
                if total is not None and total == offset:
                    size = finalize_without_transfer(job, total)
                    job.state.update(job.key, status="complete", size=size)
                    return "downloaded", size, str(job.target)
                raise DownloadError(
                    f"Server rejected resume offset {offset} for {job.url}; partial file retained."
                )
            if status not in {200, 206}:
                raise DownloadError(f"Unexpected HTTP status {status} for {job.url}")
            adopt_content_disposition_name(job, headers, offset)
            etag = headers.get("ETag")
            last_modified = headers.get("Last-Modified")
            fields: dict[str, Any] = {"status": "downloading", "size": offset}
            if etag:
                fields["etag"] = etag
            if last_modified:
                fields["last_modified"] = last_modified
            job.state.update(job.key, **fields)
            size, total = download_response(job, response, offset)
            finalize_file(job.partial, job.target)
            final_url = response.geturl()
            job.state.update(
                job.key,
                status="complete",
                size=size,
                total=total,
                final_url=redacted_url(final_url),
            )
            return "downloaded", size, str(job.target)
        except HTTPError as exc:
            if exc.code == 416 and job.partial.exists():
                _, _, total = parse_content_range(exc.headers.get("Content-Range"))
                if total is not None and total == job.partial.stat().st_size:
                    size = finalize_without_transfer(job, total)
                    return "downloaded", size, str(job.target)
            if not is_retryable_exception(exc) or attempt >= job.attempts:
                raise DownloadError(f"HTTP {exc.code} for {redacted_url(job.url)}") from exc
            retry_after = retry_after_seconds(exc.headers)
            delay = retry_after if retry_after is not None else min(job.retry_base * (2 ** (attempt - 1)), 120.0)
            delay += random.uniform(0.0, min(delay * 0.2, 5.0))
            with job.output_lock:
                print(
                    f"{job.target.name}: transient HTTP {exc.code} on attempt {attempt}/{job.attempts}; retrying in {delay:.1f}s",
                    file=sys.stderr,
                )
            time.sleep(delay)
        except (DownloadError, URLError, TimeoutError, socket.timeout, ConnectionError, OSError) as exc:
            if isinstance(exc, DestinationExistsError):
                raise
            if not is_retryable_exception(exc) or attempt >= job.attempts:
                if isinstance(exc, DownloadError):
                    raise
                raise DownloadError(f"Transfer failed for {redacted_url(job.url)}: {exc}") from exc
            delay = min(job.retry_base * (2 ** (attempt - 1)), 120.0)
            delay += random.uniform(0.0, min(delay * 0.2, 5.0))
            with job.output_lock:
                print(
                    f"{job.target.name}: transient failure on attempt {attempt}/{job.attempts}; retrying in {delay:.1f}s",
                    file=sys.stderr,
                )
            time.sleep(delay)
        finally:
            if response is not None:
                response.close()
        record = job.state.get(job.key)
    raise DownloadError(f"Download failed for {redacted_url(job.url)}")


def read_urls_from_prompt() -> list[str]:
    print("Enter one HTTP(S) URL per line. Press Enter on an empty line when finished.")
    values: list[str] = []
    while True:
        try:
            value = input("URL: ").strip()
        except EOFError:
            break
        if not value:
            break
        values.append(value)
    if not values:
        raise DownloadError("At least one URL is required.")
    return values


def prompt_destination() -> Path:
    try:
        value = input("Destination directory [current directory]: ").strip()
    except EOFError:
        value = ""
    destination = Path(value or ".").expanduser().resolve()
    destination.mkdir(parents=True, exist_ok=True)
    if not destination.is_dir():
        raise DownloadError(f"Destination is not a directory: {destination}")
    return destination


def install_signal_handlers() -> dict[int, Any]:
    previous: dict[int, Any] = {}

    def handle(signum: int, _frame: Any) -> None:
        raise InterruptedDownload(f"received signal {signum}")

    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        previous[signum] = signal.signal(signum, handle)
    return previous


def restore_signal_handlers(previous: Mapping[int, Any]) -> None:
    for signum, handler in previous.items():
        signal.signal(signum, handler)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", dest="urls", action="append", help="HTTP(S) URL. Repeat for multiple files.")
    parser.add_argument("--destination", type=Path, help="Destination directory. Defaults to the current directory interactively.")
    parser.add_argument("--workers", type=int, default=1, help="Concurrent downloads. Default: 1.")
    parser.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT, help=f"Socket timeout in seconds. Default: {DEFAULT_TIMEOUT:g}.")
    parser.add_argument("--attempts", type=int, default=DEFAULT_ATTEMPTS, help=f"Maximum attempts per URL. Default: {DEFAULT_ATTEMPTS}.")
    parser.add_argument("--retry-base", type=float, default=DEFAULT_RETRY_BASE, help=f"Initial transient retry delay in seconds. Default: {DEFAULT_RETRY_BASE:g}.")
    parser.add_argument("--log-level", choices=("DEBUG", "INFO", "WARNING", "ERROR"), default="INFO")
    return parser


def configure(args: argparse.Namespace) -> tuple[list[str], Path]:
    raw_urls = args.urls or read_urls_from_prompt()
    urls = [normalize_url(value) for value in raw_urls]
    if args.destination is None:
        destination = prompt_destination()
    else:
        destination = args.destination.expanduser().resolve()
        destination.mkdir(parents=True, exist_ok=True)
    if not destination.is_dir():
        raise DownloadError(f"Destination is not a directory: {destination}")
    if args.workers < 1:
        raise DownloadError("--workers must be at least 1.")
    if args.timeout <= 0:
        raise DownloadError("--timeout must be greater than zero.")
    if args.attempts < 1:
        raise DownloadError("--attempts must be at least 1.")
    if args.retry_base < 0:
        raise DownloadError("--retry-base cannot be negative.")
    return urls, destination


def run(args: argparse.Namespace) -> int:
    urls, destination = configure(args)
    os.umask(0o077)
    print(f"Destination: {destination}")
    print_disk_space(destination)
    opener = build_opener(SafeRedirectHandler())
    output_lock = threading.Lock()
    previous_handlers = install_signal_handlers()
    downloaded = 0
    skipped = 0
    failed = 0
    try:
        with destination_lock(destination):
            # Load the index after acquiring the directory lock so a previous
            # cooperating process cannot make this run use stale reservations.
            state = StateStore(destination / STATE_FILENAME)
            jobs, skipped = prepare_jobs(
                urls,
                destination,
                state,
                args.timeout,
                args.attempts,
                args.retry_base,
                opener,
                output_lock,
            )
            if not jobs:
                print(f"Nothing to download. Already complete: {skipped}")
                return 0
            print(f"Queued {len(jobs)} file(s); concurrent workers: {args.workers}")
            if args.workers == 1:
                for index, job in enumerate(jobs, start=1):
                    print(f"\n[{index}/{len(jobs)}] {redacted_url(job.url)}")
                    print(f"Target: {job.target}")
                    if job.partial.exists():
                        print(f"Resuming partial file at {human_bytes(job.partial.stat().st_size)}")
                    try:
                        outcome, size, target = download_one(job)
                        if outcome == "downloaded":
                            downloaded += 1
                            print(f"Download complete: {target} ({human_bytes(size)})")
                        else:
                            skipped += 1
                    except InterruptedDownload:
                        raise
                    except Exception as exc:  # noqa: BLE001 - continue with remaining URLs
                        failed += 1
                        print(f"Download failed: {exc}", file=sys.stderr)
                        print(f"Partial file retained when available: {job.partial}", file=sys.stderr)
            else:
                import concurrent.futures

                with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers, thread_name_prefix="url-download") as pool:
                    futures = {pool.submit(download_one, job): job for job in jobs}
                    for future in concurrent.futures.as_completed(futures):
                        job = futures[future]
                        try:
                            outcome, size, target = future.result()
                            if outcome == "downloaded":
                                downloaded += 1
                                with output_lock:
                                    print(f"Download complete: {target} ({human_bytes(size)})")
                            else:
                                skipped += 1
                        except InterruptedDownload:
                            raise
                        except Exception as exc:  # noqa: BLE001 - continue with remaining URLs
                            failed += 1
                            with output_lock:
                                print(f"Download failed for {redacted_url(job.url)}: {exc}", file=sys.stderr)
                                print(f"Partial file retained when available: {job.partial}", file=sys.stderr)
    finally:
        restore_signal_handlers(previous_handlers)
    print(f"\nSummary: downloaded={downloaded}, skipped={skipped}, failed={failed}")
    return 1 if failed else 0


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    logging.basicConfig(
        level=getattr(logging, args.log_level),
        format="%(asctime)s %(levelname)s %(message)s",
        datefmt="%Y-%m-%d %H:%M:%S",
    )
    try:
        return run(args)
    except InterruptedDownload as exc:
        print(f"\nInterrupted: {exc}. Partial files were retained for resumption.", file=sys.stderr)
        return 130
    except (DownloadError, EOFError, KeyboardInterrupt) as exc:
        if isinstance(exc, KeyboardInterrupt):
            print("\nInterrupted. Partial files were retained for resumption.", file=sys.stderr)
        else:
            print(f"Error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
