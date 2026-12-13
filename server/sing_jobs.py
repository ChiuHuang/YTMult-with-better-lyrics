# Server-side Sing separation + Music Haptics event analysis.
#
# The phone uploads one downloaded song; one worker thread decodes it,
# runs the configured separator, analyzes the mix into haptics events and
# encodes both stems to AAC for range streaming back to the phone. The
# separator itself is deliberately external: YTMU_SING_SEPARATOR_CMD is a
# command template with {input} {vocals} {instrumental} placeholders that
# must write two WAV files. That keeps this deployment free of a bundled
# ML runtime (the lyrics container has neither torch nor onnxruntime) and
# lets the operator point it at demucs/UVR/a future ONNX runner.
#
# Everything here fails closed: no token-sealed route lives in
# routes_sing.py, uploads are capped, jobs are keyed by an 11-char video
# id plus a source-content fingerprint. The server keeps NO cache: a
# finished job's stems are deleted and its registry row removed, so the
# phone downloads the stems once and caches them on-device. In-flight
# jobs are still swept after RETENTION_S if a worker dies mid-flight.
import hashlib
import json
import math
import os
import queue
import re
import shlex
import shutil
import subprocess
import threading
import time
import wave
from array import array

_BASE = os.environ.get('YTMU_SING_DIR', os.path.join('database', 'sing'))
_JOBS_FILE = os.environ.get(
    'YTMU_SING_JOBS_FILE',
    os.path.join(os.path.dirname(_BASE) or '.', 'sing_jobs.json'))
MODEL_VERSION = os.environ.get('YTMU_SING_MODEL_VERSION', 'external-v1')
MAX_UPLOAD_BYTES = int(os.environ.get('YTMU_SING_MAX_BYTES', '25000000'))
MAX_DURATION_S = float(os.environ.get('YTMU_SING_MAX_DURATION_S', '900'))
RETENTION_S = int(os.environ.get('YTMU_SING_RETENTION_S', str(7 * 86400)))

_VID_RE = re.compile(r'^[A-Za-z0-9_-]{11}$')
_LOCK = threading.Lock()
_QUEUE = queue.Queue()
_WORKER_STARTED = False
_STAGE_PROGRESS = {
    'queued': 0, 'decoding': 10, 'separating': 35, 'analyzing': 80,
    'encoding': 90, 'ready': 100,
}


class SingJobError(Exception):
    pass


def _now():
    return time.time()


def _load_jobs():
    try:
        with open(_JOBS_FILE, 'r', encoding='utf-8') as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _save_jobs(jobs):
    os.makedirs(os.path.dirname(_JOBS_FILE) or '.', exist_ok=True)
    tmp = _JOBS_FILE + '.tmp'
    with open(tmp, 'w', encoding='utf-8') as f:
        json.dump(jobs, f, indent=2, sort_keys=True)
    os.replace(tmp, _JOBS_FILE)


def _set_job(vid, **fields):
    with _LOCK:
        jobs = _load_jobs()
        rec = dict(jobs.get(vid) or {})
        rec.update(fields)
        rec['vid'] = vid
        rec['updated_at'] = _now()
        if 'state' in fields:
            rec['progress'] = _STAGE_PROGRESS.get(fields['state'], rec.get('progress', 0))
        jobs[vid] = rec
        _save_jobs(jobs)
        return dict(rec)


def get_job(vid):
    if not _VID_RE.match(vid or ''):
        return None
    with _LOCK:
        rec = _load_jobs().get(vid)
        return dict(rec) if rec else None


def job_dir(vid, fingerprint):
    return os.path.join(_BASE, vid, fingerprint)


def _sweep_expired():
    # Only in-flight rows: a finished job is forgotten immediately in
    # process() (no server cache). A worker that died mid-job leaves a
    # stale row; sweep those after RETENTION_S so disk does not leak.
    cutoff = _now() - RETENTION_S
    with _LOCK:
        jobs = _load_jobs()
        changed = False
        for vid, rec in list(jobs.items()):
            if rec.get('state') == 'ready' or float(rec.get('updated_at') or 0) >= cutoff:
                continue
            fp = rec.get('fingerprint') or ''
            if fp:
                shutil.rmtree(job_dir(vid, fp), ignore_errors=True)
            jobs.pop(vid, None)
            changed = True
        if changed:
            _save_jobs(jobs)


def forget_job(vid):
    """Drop a finished job entirely: files and registry row (no cache)."""
    with _LOCK:
        jobs = _load_jobs()
        rec = jobs.pop(vid, None)
        if rec:
            _save_jobs(jobs)
    if rec and rec.get('fingerprint'):
        shutil.rmtree(job_dir(vid, rec['fingerprint']), ignore_errors=True)


def submit(vid, fileobj, filename='', duration_hint=0.0):
    """Store one uploaded song and queue it. Returns the job record."""
    if not _VID_RE.match(vid or ''):
        raise SingJobError('invalid video_id')
    _sweep_expired()
    os.makedirs(_BASE, exist_ok=True)
    tmp_dir = os.path.join(_BASE, 'tmp')
    os.makedirs(tmp_dir, exist_ok=True)
    tmp_path = os.path.join(tmp_dir, f'up-{os.getpid()}-{int(_now()*1000)}')
    digest = hashlib.sha256()
    total = 0
    try:
        with open(tmp_path, 'wb') as out:
            while True:
                chunk = fileobj.read(1024 * 1024)
                if not chunk:
                    break
                total += len(chunk)
                if total > MAX_UPLOAD_BYTES:
                    raise SingJobError('upload exceeds the size limit')
                digest.update(chunk)
                out.write(chunk)
    except BaseException:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise
    if total == 0:
        os.unlink(tmp_path)
        raise SingJobError('empty upload')
    fingerprint = digest.hexdigest()[:16]
    existing = get_job(vid)
    if (existing and existing.get('fingerprint') == fingerprint
            and existing.get('model_version') == MODEL_VERSION
            and existing.get('state') in ('queued', 'decoding', 'separating',
                                           'analyzing', 'encoding')):
        os.unlink(tmp_path)
        return existing
    ext = os.path.splitext(filename or '')[1].lower()
    if not re.fullmatch(r'\.[a-z0-9]{1,5}', ext):
        ext = '.bin'
    dest_dir = job_dir(vid, fingerprint)
    os.makedirs(dest_dir, exist_ok=True)
    dest = os.path.join(dest_dir, 'source' + ext)
    os.replace(tmp_path, dest)
    rec = _set_job(vid, fingerprint=fingerprint, model_version=MODEL_VERSION,
                   state='queued', stage='queued', error=None,
                   size_bytes=total, duration_hint=float(duration_hint or 0),
                   created_at=_now(), source_name=os.path.basename(dest))
    _QUEUE.put((vid, fingerprint))
    print(f'[SING] queued vid={vid} fp={fingerprint} bytes={total}')
    return rec


def queue_assembled(vid, fingerprint, total, source_name, duration_hint=0.0):
    """Queue a job whose source was assembled from parallel parts."""
    rec = _set_job(vid, fingerprint=fingerprint, model_version=MODEL_VERSION,
                   state='queued', stage='queued', error=None,
                   size_bytes=total, duration_hint=float(duration_hint or 0),
                   created_at=_now(), source_name=source_name)
    _QUEUE.put((vid, fingerprint))
    print(f'[SING] queued (assembled) vid={vid} fp={fingerprint} bytes={total}')
    return rec


def cancel(vid):
    rec = get_job(vid)
    if not rec:
        return None
    return _set_job(vid, state='failed', stage='cancelled',
                    error='cancelled by device')


def _ffmpeg():
    return os.environ.get('YTMU_FFMPEG', 'ffmpeg')


def decode_audio(source, wav_path):
    if not shutil.which(_ffmpeg()):
        raise SingJobError('ffmpeg is not installed on the server')
    proc = subprocess.run(
        [_ffmpeg(), '-y', '-i', source, '-vn', '-ac', '2', '-ar', '44100',
         '-c:a', 'pcm_s16le', wav_path],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=600)
    if proc.returncode != 0 or not os.path.isfile(wav_path):
        raise SingJobError('audio decode failed')


def separate_stems(wav_path, vocals_path, instrumental_path):
    template = os.environ.get('YTMU_SING_SEPARATOR_CMD', '').strip()
    if not template:
        raise SingJobError('separator is not configured '
                           '(YTMU_SING_SEPARATOR_CMD)')
    argv = [part.replace('{input}', wav_path)
            .replace('{vocals}', vocals_path)
            .replace('{instrumental}', instrumental_path)
            for part in shlex.split(template)]
    proc = subprocess.run(argv, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL, timeout=3600)
    if proc.returncode != 0:
        raise SingJobError('separation failed')
    for path in (vocals_path, instrumental_path):
        if not os.path.isfile(path) or os.path.getsize(path) == 0:
            raise SingJobError('separator produced no stem')


def encode_aac(wav_path, m4a_path):
    if not shutil.which(_ffmpeg()):
        raise SingJobError('ffmpeg is not installed on the server')
    proc = subprocess.run(
        [_ffmpeg(), '-y', '-i', wav_path, '-vn', '-c:a', 'aac',
         '-b:a', '256k', m4a_path],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=600)
    if proc.returncode != 0 or not os.path.isfile(m4a_path):
        raise SingJobError('stem encode failed')


def analyze_haptics(wav_path):
    """RMS/bass/onset analysis of the decoded mix, stdlib only.

    Mirrors the client's own smoothing constants so server events feel like
    the existing Taptic A/B 'beat and bass' pass, but computed once on the
    server instead of per chunk on the phone.
    """
    with wave.open(wav_path, 'rb') as w:
        channels = w.getnchannels()
        rate = w.getframerate()
        frames = w.getnframes()
        raw = w.readframes(frames)
    if rate <= 0 or frames <= 0:
        raise SingJobError('decoded audio is empty')
    duration = frames / rate
    if duration > MAX_DURATION_S:
        raise SingJobError('song exceeds the duration limit')
    samples = array('h')
    samples.frombytes(raw[:len(raw) - (len(raw) % 2)])
    block = max(1, int(rate * 0.05))
    levels = []
    taps = []
    level = 0.0
    fast = 0.0
    slow = 0.0
    last_hit = -1.0
    # Mono block RMS series first; the smoothing below runs per block.
    rms_series = []
    step = channels
    for start in range(0, len(samples) - step + 1, block * step):
        seg = samples[start:start + block * step:step] if step > 1 else samples[start:start + block]
        if not seg:
            break
        energy = 0.0
        for v in seg:
            x = v / 32768.0
            energy += x * x
        rms_series.append(math.sqrt(energy / len(seg)))
    for i, rms in enumerate(rms_series):
        t = i * 0.05
        target = min(1.0, 2.5 * rms)
        if i == 0:
            level = target
        level += (target - level) * (0.72 if target > level else 0.40)
        if i % 2 == 0:
            levels.append({'t': round(t, 3), 'level': round(level, 4)})
        fast += 0.65 * (rms - fast)
        slow += 0.09 * (rms - slow)
        if t > 0.12 and t - last_hit >= 0.16 and fast > max(0.018, 1.7 * slow):
            last_hit = t
            taps.append({
                't': round(t, 3),
                'intensity': round(min(1.0, 0.35 + 5.0 * (fast - slow)), 4),
                'sharpness': 0.9,
            })
    return {'version': 1, 'duration': round(duration, 3),
            'level_hop_s': 0.1, 'levels': levels, 'taps': taps}


def _check_current(vid, fingerprint):
    rec = get_job(vid)
    if not rec or rec.get('fingerprint') != fingerprint:
        raise SingJobError('job superseded')
    if rec.get('stage') == 'cancelled':
        raise SingJobError('cancelled by device')
    return rec


def assemble_chunks(vid, upload_id, total_chunks, filename, ext):
    """Concatenate the phone's parallel upload parts into the source file
    (byte order is the phone's split, so the result is bit-identical)."""
    if not re.fullmatch(r'[A-Za-z0-9-]{8,64}', upload_id or ''):
        raise SingJobError('invalid upload_id')
    parts_dir = os.path.join(_BASE, 'parts', vid, upload_id)
    paths = [os.path.join(parts_dir, f'part-{i}') for i in range(int(total_chunks))]
    if any(not os.path.isfile(p) for p in paths):
        raise SingJobError('missing upload part')
    digest = hashlib.sha256()
    total = 0
    for p in paths:
        with open(p, 'rb') as f:
            while True:
                chunk = f.read(1024 * 1024)
                if not chunk:
                    break
                total += len(chunk)
                if total > MAX_UPLOAD_BYTES:
                    raise SingJobError('upload exceeds the size limit')
                digest.update(chunk)
    fingerprint = digest.hexdigest()[:16]
    dest_dir = job_dir(vid, fingerprint)
    os.makedirs(dest_dir, exist_ok=True)
    dest = os.path.join(dest_dir, 'source' + ext)
    with open(dest, 'wb') as out:
        for p in paths:
            with open(p, 'rb') as f:
                shutil.copyfileobj(f, out, 1024 * 1024)
    shutil.rmtree(os.path.join(_BASE, 'parts', vid, upload_id), ignore_errors=True)
    return fingerprint, total, os.path.basename(dest), dest


def save_part(vid, upload_id, index, fileobj):
    if not _VID_RE.match(vid or '') or not re.fullmatch(r'[A-Za-z0-9-]{8,64}', upload_id or ''):
        raise SingJobError('invalid part address')
    if int(index) < 0 or int(index) > 64:
        raise SingJobError('invalid part index')
    parts_dir = os.path.join(_BASE, 'parts', vid, upload_id)
    os.makedirs(parts_dir, exist_ok=True)
    dest = os.path.join(parts_dir, f'part-{int(index)}')
    total = 0
    with open(dest, 'wb') as out:
        while True:
            chunk = fileobj.read(1024 * 1024)
            if not chunk:
                break
            total += len(chunk)
            if total > MAX_UPLOAD_BYTES:
                raise SingJobError('part exceeds the size limit')
            out.write(chunk)
    return total


def process(vid, fingerprint):
    """Run one queued job to completion (also the worker's unit of work)."""
    directory = job_dir(vid, fingerprint)
    try:
        rec = _check_current(vid, fingerprint)
        source = os.path.join(directory, rec.get('source_name') or '')
        if not os.path.isfile(source):
            raise SingJobError('uploaded source is missing')
        _set_job(vid, state='decoding', stage='decoding', error=None)
        wav_path = os.path.join(directory, 'input.wav')
        decode_audio(source, wav_path)
        _check_current(vid, fingerprint)
        _set_job(vid, state='separating', stage='separating')
        vocals_wav = os.path.join(directory, 'vocals.wav')
        inst_wav = os.path.join(directory, 'instrumental.wav')
        separate_stems(wav_path, vocals_wav, inst_wav)
        _check_current(vid, fingerprint)
        _set_job(vid, state='analyzing', stage='analyzing')
        events = analyze_haptics(wav_path)
        with open(os.path.join(directory, 'haptics.json'), 'w', encoding='utf-8') as f:
            json.dump(events, f)
        _check_current(vid, fingerprint)
        _set_job(vid, state='encoding', stage='encoding')
        encode_aac(vocals_wav, os.path.join(directory, 'vocals.m4a'))
        encode_aac(inst_wav, os.path.join(directory, 'instrumental.m4a'))
        for path in (source, wav_path, vocals_wav, inst_wav):
            try:
                os.unlink(path)
            except OSError:
                pass
        _set_job(vid, state='ready', stage='ready', error=None,
                 duration=events.get('duration'), ready_at=_now())
        print(f'[SING] ready vid={vid} duration={events.get("duration")} '
              f'(streaming only; phone caches locally)')
        # No server cache: once the phone has fetched the stems it owns
        # them. forget_job is called by the download route after the
        # last stem is served (see routes_sing._maybe_forget). A job
        # nobody fetches is swept as stale by submit().
    except SingJobError as e:
        rec = get_job(vid)
        if rec and rec.get('fingerprint') == fingerprint and rec.get('stage') != 'cancelled':
            _set_job(vid, state='failed', stage='failed', error=str(e)[:300])
        print(f'[SING] failed vid={vid}: {e}')


def _worker_loop():
    while True:
        vid, fingerprint = _QUEUE.get()
        try:
            process(vid, fingerprint)
        finally:
            _QUEUE.task_done()


def start_worker():
    global _WORKER_STARTED
    if _WORKER_STARTED:
        return
    _WORKER_STARTED = True
    threading.Thread(target=_worker_loop, daemon=True,
                     name='ytmu-sing-worker').start()


def stem_path(vid, stem):
    rec = get_job(vid)
    if not rec or rec.get('state') != 'ready':
        return None
    name = {'vocals': 'vocals.m4a', 'instrumental': 'instrumental.m4a',
            'haptics': 'haptics.json'}.get(stem)
    if not name:
        return None
    path = os.path.join(job_dir(vid, rec.get('fingerprint') or ''), name)
    return path if os.path.isfile(path) else None
