# Server-side Sing + Music Haptics routes.
#
# POST /api/sing/jobs            upload one downloaded song (device token)
# GET  /api/sing/jobs/<vid>      status + signed stem URLs (device token)
# POST /api/sing/jobs/<vid>/cancel
# GET  /api/sing/<vid>/<stem>    range-streamed stem / haptics JSON
#                                (signed URL: exp + HMAC over the device's
#                                stored token hash, so AVPlayer can load it
#                                without ever seeing the raw token).
#                                No server cache: a stem is deleted once
#                                the phone reports it cached (POST
#                                /api/sing/jobs/<vid>/done), so the phone
#                                owns the only copy from then on.
#
# Gated twice: the sing.server_enabled app setting (default off) and a
# paired debug-device token. Uploading whole songs to a public endpoint
# must never be reachable by accident.
import hashlib
import hmac
import re
import time

from flask import request, jsonify, send_file

from .app import app
from . import app_settings, debug_mode
from . import sing_jobs

_VID_RE = re.compile(r'^[A-Za-z0-9_-]{11}$')
_URL_TTL = 3600


def _enabled():
    return app_settings.flag('sing.server_enabled', False)


def _device():
    token = request.headers.get('X-YTMU-Debug-Token', '')
    return debug_mode.verify_read(token)


def _sign(vid, stem, fingerprint, device_id, exp):
    key = (debug_mode.token_hash_for_device(device_id) or '').encode()
    msg = f'{vid}:{stem}:{fingerprint}:{exp}'.encode()
    return hmac.new(key, msg, hashlib.sha256).hexdigest()


def _public_job(rec):
    out = {
        'ok': True,
        'video_id': rec.get('vid'),
        'state': rec.get('state'),
        'stage': rec.get('stage'),
        'progress': rec.get('progress', 0),
        'error': rec.get('error'),
        'duration': rec.get('duration'),
        'model_version': rec.get('model_version'),
    }
    return out


@app.route('/api/sing/jobs', methods=['POST'])
def api_sing_submit():
    if not _enabled():
        return jsonify({'ok': False, 'error': 'server Sing is disabled'}), 404
    device = _device()
    if not device:
        return jsonify({'ok': False, 'error': 'unknown or revoked token'}), 401
    vid = (request.form.get('video_id') or '').strip()
    if not _VID_RE.match(vid):
        return jsonify({'ok': False, 'error': 'invalid video_id'}), 400
    upload = request.files.get('audio')
    if upload is None:
        return jsonify({'ok': False, 'error': 'missing audio file'}), 400
    try:
        duration = float(request.form.get('duration') or 0)
    except (TypeError, ValueError):
        duration = 0.0
    try:
        rec = sing_jobs.submit(vid, upload.stream, upload.filename or '',
                               duration_hint=duration)
    except sing_jobs.SingJobError as e:
        return jsonify({'ok': False, 'error': str(e)}), 400
    return jsonify(_public_job(rec))


@app.route('/api/sing/jobs/<vid>/part', methods=['POST'])
def api_sing_part(vid):
    """One parallel upload part (phone splits the file 3 ways so the
    whole-song transfer runs at ~3x a single stream; parts land as
    files, merge assembles them byte-identically)."""
    if not _enabled():
        return jsonify({'ok': False, 'error': 'server Sing is disabled'}), 404
    if not _device():
        return jsonify({'ok': False, 'error': 'unknown or revoked token'}), 401
    if not _VID_RE.match(vid):
        return jsonify({'ok': False, 'error': 'invalid video_id'}), 400
    upload = request.files.get('part')
    if upload is None:
        return jsonify({'ok': False, 'error': 'missing part file'}), 400
    try:
        written = sing_jobs.save_part(vid, request.form.get('upload_id') or '',
                                      int(request.form.get('index', -1)),
                                      upload.stream)
    except (ValueError, sing_jobs.SingJobError) as e:
        return jsonify({'ok': False, 'error': str(e)}), 400
    return jsonify({'ok': True, 'bytes': written})


@app.route('/api/sing/jobs/<vid>/merge', methods=['POST'])
def api_sing_merge(vid):
    """Assemble parallel parts into the source file and queue the job."""
    if not _enabled():
        return jsonify({'ok': False, 'error': 'server Sing is disabled'}), 404
    if not _device():
        return jsonify({'ok': False, 'error': 'unknown or revoked token'}), 401
    body = request.get_json(silent=True) or {}
    if not _VID_RE.match(vid):
        return jsonify({'ok': False, 'error': 'invalid video_id'}), 400
    try:
        total_chunks = int(body.get('total_chunks') or 0)
    except (TypeError, ValueError):
        total_chunks = 0
    try:
        duration = float(body.get('duration') or 0)
    except (TypeError, ValueError):
        duration = 0.0
    ext = (body.get('ext') or '.m4a').lower()
    if ext not in ('.m4a', '.aac', '.mp3', '.opus', '.ogg', '.wav', '.caf'):
        ext = '.m4a'
    try:
        fingerprint, total, source_name, _dest = sing_jobs.assemble_chunks(
            vid, body.get('upload_id') or '', total_chunks,
            body.get('filename') or '', ext)
        rec = sing_jobs.queue_assembled(vid, fingerprint, total, source_name,
                                        duration_hint=duration)
    except sing_jobs.SingJobError as e:
        return jsonify({'ok': False, 'error': str(e)}), 400
    return jsonify(_public_job(rec))


@app.route('/api/sing/jobs/<vid>', methods=['GET'])
def api_sing_status(vid):
    if not _enabled():
        return jsonify({'ok': False, 'error': 'server Sing is disabled'}), 404
    device = _device()
    if not device:
        return jsonify({'ok': False, 'error': 'unknown or revoked token'}), 401
    rec = sing_jobs.get_job(vid)
    if not rec:
        return jsonify({'ok': False, 'error': 'no job for this video'}), 404
    out = _public_job(rec)
    if rec.get('state') == 'ready':
        exp = int(time.time()) + _URL_TTL
        fp = rec.get('fingerprint') or ''
        base = f'/api/sing/{vid}'
        out['expires_at'] = exp
        out['urls'] = {
            stem: (f'{base}/{stem}.m4a?dev={device.get("id")}&exp={exp}&sig='
                   f'{_sign(vid, stem, fp, device.get("id"), exp)}')
            for stem in ('vocals', 'instrumental')
        }
        out['urls']['haptics'] = (
            f'{base}/haptics.json?dev={device.get("id")}&exp={exp}&sig='
            f'{_sign(vid, "haptics", fp, device.get("id"), exp)}')
    return jsonify(out)


@app.route('/api/sing/jobs/<vid>/cancel', methods=['POST'])
def api_sing_cancel(vid):
    if not _enabled():
        return jsonify({'ok': False, 'error': 'server Sing is disabled'}), 404
    if not _device():
        return jsonify({'ok': False, 'error': 'unknown or revoked token'}), 401
    rec = sing_jobs.cancel(vid)
    if not rec:
        return jsonify({'ok': False, 'error': 'no job for this video'}), 404
    return jsonify(_public_job(rec))


@app.route('/api/sing/jobs/<vid>/done', methods=['POST'])
def api_sing_done(vid):
    """Phone reports it cached the stems locally: forget the job."""
    if not _enabled():
        return jsonify({'ok': False, 'error': 'server Sing is disabled'}), 404
    if not _device():
        return jsonify({'ok': False, 'error': 'unknown or revoked token'}), 401
    sing_jobs.forget_job(vid)
    return jsonify({'ok': True})


@app.route('/api/sing/<vid>/<stem_name>', methods=['GET'])
def api_sing_stream(vid, stem_name):
    if not _enabled():
        return jsonify({'ok': False, 'error': 'server Sing is disabled'}), 404
    stem = {'vocals.m4a': 'vocals', 'instrumental.m4a': 'instrumental',
            'haptics.json': 'haptics'}.get(stem_name)
    if not stem or not _VID_RE.match(vid):
        return jsonify({'ok': False, 'error': 'not found'}), 404
    rec = sing_jobs.get_job(vid)
    if not rec:
        return jsonify({'ok': False, 'error': 'not found'}), 404
    exp = request.args.get('exp') or ''
    sig = request.args.get('sig') or ''
    device_id = request.args.get('dev') or ''
    try:
        exp_i = int(exp)
    except (TypeError, ValueError):
        exp_i = 0
    expected = _sign(vid, stem, rec.get('fingerprint') or '', device_id, exp)
    if (exp_i < int(time.time()) or not device_id
            or not hmac.compare_digest(expected, sig)):
        return jsonify({'ok': False, 'error': 'invalid or expired link'}), 403
    path = sing_jobs.stem_path(vid, stem)
    if not path:
        return jsonify({'ok': False, 'error': 'not found'}), 404
    response = send_file(path, conditional=True,
                         mimetype='application/json' if stem == 'haptics'
                         else 'audio/mp4')
    response.headers['Cache-Control'] = 'private, max-age=3600'
    from .file_access import track_response
    return track_response(response, f'sing/{vid}/{stem_name}', path)


sing_jobs.start_worker()
