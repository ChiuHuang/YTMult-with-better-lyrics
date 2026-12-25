# Per-file access log + bandwidth accounting for every file this server
# sends: /static assets, admin log/capture downloads, and Sing stems
# (the only streamed files AVPlayer fetches with Range, so counting the
# file size would lie -- we count bytes actually yielded to the client).
# 304/HEAD/range-abort all record the true wire bytes. Persisted to
# database/file_access_stats.json (aggregates, throttled flush like
# usage_stats) + database/file_access.log.jsonl (one line per access).
# Read by GET /api/admin/file-access and merged into /api/admin/files.
import json
import os
import threading
import time as time_module
from collections import deque
from datetime import datetime, timezone

from flask import request

from .app import app
from .paths import FILE_ACCESS_STATS_FILE, FILE_ACCESS_LOG_FILE

_STATS_PATH = FILE_ACCESS_STATS_FILE
_LOG_PATH = FILE_ACCESS_LOG_FILE
_LOCK = threading.Lock()
_S = None          # {'files': {key: {...}}, 'total_requests': int, 'total_bytes': int}
_RECENT = deque(maxlen=300)
_DIRTY = 0
_LAST_SAVE = 0.0
_SAVE_EVERY_S = 20
_SAVE_EVERY_N = 50
_LOG_ROTATE_BYTES = 5 * 1024 * 1024
_LOG_LINES_SINCE_CHECK = 0


def _blank():
    return {'files': {}, 'total_requests': 0, 'total_bytes': 0}


def _load():
    global _S
    with _LOCK:
        if _S is not None:
            return _S
        _S = _blank()
        try:
            with open(_STATS_PATH, 'r', encoding='utf-8') as f:
                d = json.load(f)
            if isinstance(d.get('files'), dict):
                _S['files'] = d['files']
            _S['total_requests'] = int(d.get('total_requests', 0))
            _S['total_bytes'] = int(d.get('total_bytes', 0))
        except Exception:
            pass
        # Seed the recent ring from the tail of the jsonl log so a restart
        # does not blank the access log panel.
        try:
            with open(_LOG_PATH, 'r', encoding='utf-8') as f:
                for line in f:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        _RECENT.append(json.loads(line))
                    except Exception:
                        continue
        except Exception:
            pass
        return _S


def _save_locked():
    global _DIRTY, _LAST_SAVE
    try:
        os.makedirs(os.path.dirname(_STATS_PATH) or '.', exist_ok=True)
        tmp = _STATS_PATH + '.tmp'
        with open(tmp, 'w', encoding='utf-8') as f:
            json.dump(_S, f, ensure_ascii=False)
        os.replace(tmp, _STATS_PATH)
    except Exception as e:
        print(f"[FILE-ACCESS] [WARN] save failed: {e}")
    _DIRTY = 0
    _LAST_SAVE = time_module.time()


def client_ip():
    xff = (request.headers.get('X-Forwarded-For') or '').split(',')[0].strip()
    return (request.headers.get('CF-Connecting-IP') or xff
            or request.remote_addr or '')[:80]


def human_bytes(n):
    n = int(n or 0)
    for unit in ('B', 'KB', 'MB', 'GB', 'TB'):
        if n < 1024 or unit == 'TB':
            return f"{n:.1f}{unit}" if unit != 'B' else f"{n}B"
        n /= 1024


def record(label, path, bytes_sent, status, ip='', ua=''):
    """Count one completed (or aborted) file response. Never raises."""
    global _DIRTY, _LOG_LINES_SINCE_CHECK
    try:
        s = _load()
        now = time_module.time()
        ts = datetime.fromtimestamp(now, tz=timezone.utc).isoformat()
        label = (label or path or 'unknown')[:240]
        path = (path or label)[:400]
        bytes_sent = int(bytes_sent or 0)
        event = {
            'ts': ts, 'label': label, 'path': path,
            'bytes': bytes_sent, 'status': int(status or 0),
            'ip': (ip or '')[:80], 'ua': (ua or '')[:160],
        }
        with _LOCK:
            rec = s['files'].get(label)
            if rec is None:
                rec = {'label': label, 'path': path, 'requests': 0,
                       'bytes': 0, 'first_ts': ts, 'last_ts': ts,
                       'last_ip': '', 'last_status': 0}
                s['files'][label] = rec
            rec['path'] = path
            rec['requests'] += 1
            rec['bytes'] += bytes_sent
            rec['last_ts'] = ts
            rec['last_ip'] = event['ip']
            rec['last_status'] = event['status']
            s['total_requests'] += 1
            s['total_bytes'] += bytes_sent
            _RECENT.append(event)
            _DIRTY += 1
            try:
                os.makedirs(os.path.dirname(_LOG_PATH) or '.', exist_ok=True)
                with open(_LOG_PATH, 'a', encoding='utf-8') as f:
                    f.write(json.dumps(event, ensure_ascii=False) + '\n')
                _LOG_LINES_SINCE_CHECK += 1
                if _LOG_LINES_SINCE_CHECK >= 100:
                    _LOG_LINES_SINCE_CHECK = 0
                    if os.path.getsize(_LOG_PATH) > _LOG_ROTATE_BYTES:
                        os.replace(_LOG_PATH, _LOG_PATH + '.1')
            except Exception:
                pass
            if _DIRTY >= _SAVE_EVERY_N or now - _LAST_SAVE >= _SAVE_EVERY_S:
                _save_locked()
    except Exception as e:
        print(f"[FILE-ACCESS] [WARN] record failed: {e}")


def track_response(response, label, path):
    """Wrap a file response so bytes are counted as they are yielded,
    including a client abort mid-download (GeneratorExit -> finally)."""
    ip = client_ip()
    ua = request.headers.get('User-Agent', '')
    status = response.status_code
    orig = response.response

    def gen():
        total = 0
        try:
            for chunk in orig:
                if chunk:
                    total += len(chunk) if isinstance(chunk, (bytes, bytearray)) \
                        else len(str(chunk).encode('utf-8'))
                yield chunk
        finally:
            try:
                close = getattr(orig, 'close', None)
                if close:
                    close()
            except Exception:
                pass
            record(label, path, total, status, ip, ua)

    response.response = gen()
    return response


@app.after_request
def _track_static(response):
    # Flask's built-in static handler is the one file route we do not wrap
    # explicitly at its return site.
    if request.endpoint == 'static':
        return track_response(response, request.path.lstrip('/'), request.path)
    return response


def snapshot(limit=100):
    """{total_requests, total_bytes, files:[...by bytes desc], recent:[...]}"""
    try:
        s = _load()
        with _LOCK:
            files = [dict(v) for v in s['files'].values()]
            total_requests, total_bytes = s['total_requests'], s['total_bytes']
            recent = list(_RECENT)
        files.sort(key=lambda r: r.get('bytes', 0), reverse=True)
        for r in files:
            r['bytes_human'] = human_bytes(r.get('bytes', 0))
        recent.reverse()
        return {
            'total_requests': total_requests,
            'total_bytes': total_bytes,
            'total_bytes_human': human_bytes(total_bytes),
            'files': files,
            'recent': recent[:max(1, min(int(limit or 100), 300))],
        }
    except Exception:
        return {'total_requests': 0, 'total_bytes': 0,
                'total_bytes_human': '0B', 'files': [], 'recent': []}


def by_label():
    s = _load()
    with _LOCK:
        return {k: dict(v) for k, v in s['files'].items()}


def clear():
    global _DIRTY
    s = _load()
    with _LOCK:
        s['files'] = {}
        s['total_requests'] = 0
        s['total_bytes'] = 0
        _RECENT.clear()
        _DIRTY = 0
        _save_locked()
    try:
        if os.path.exists(_LOG_PATH):
            open(_LOG_PATH, 'w', encoding='utf-8').close()
    except Exception:
        pass
