"""GPU shader and memory-controller feed: uv run bridge.py.

One loopback owner, two isolated Apple-signed helpers. No injected workload,
root access, daemon attachment, or archive of ongoing captures.
"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import threading
import time

from helper import CaptureError, Helper, ROOT

STOP = threading.Event()
LOCK = threading.Lock()
DEMAND = threading.Event()
LAST_REQUEST = 0.0
STATE = {'core': {'status': 'starting'}, 'controller': {'status': 'starting'}}
PER_CORE_BODY = None
SOURCE = 'IOReport / AMC / PRIM GFX DCS'
# Helper state lives for the whole service run. /private/tmp is swept of files
# older than 48 hours, which removed the decoder's catalog two days after start.
STATE_DIRECTORY = Path.home() / 'Library/Caches/m5-max-dashboard'
PER_CORE_FILE = STATE_DIRECTORY / 'gpu-per-core.json'


def publish(key, value, per_core_body=None):
    global PER_CORE_BODY
    with LOCK:
        previous = STATE[key]['status']
        STATE[key] = value
        if per_core_body is not None:
            PER_CORE_BODY = per_core_body
    if previous != value['status']:
        print(key + ': ' + value['status'], flush=True)


UNIT_SPECS = (
    ('mxu', 'MXU Utilization'),
    ('limiter', 'Shader Core Limiter'),
    ('alu', 'ALU Utilization'),
    ('address_gen', 'Address Generation Utilization'),
    ('control_flow', 'Control Flow Utilization'),
    ('occupancy', 'Compute Occupancy'),
    ('l1', 'L1 Total Occupancy'),
    ('shader', 'Shader Core Utilization'),
)
UNIT_NAMES = {name: key for key, name in UNIT_SPECS}


def quiet_core(metric_names):
    return {
        'units': {key: (0.0, 0.0) for key, _ in UNIT_SPECS},
        'derived': {name: (0.0, 0.0) for name in metric_names},
    }


def _round_val(v):
    if v is None or not math.isfinite(v):
        return None
    if abs(v) >= 1000:
        return round(v, 1)
    if abs(v) >= 10:
        return round(v, 2)
    return round(v, 4)


def decode_shader(directory, fallback_metrics=()):
    out_file = directory / 'derived.json'
    out_file.unlink(missing_ok=True)
    decoder = subprocess.run(
        [str(ROOT / 'shader-decode'), str(directory / 'catalog.json'),
         str(directory / 'capture'), str(out_file), '0', '--derived'],
        capture_output=True, timeout=15,
    )
    # 1 marks individual rings that failed to parse; anything else decoded nothing.
    if decoder.returncode not in (0, 1) or not out_file.is_file():
        raise RuntimeError(f'Shader decoder failed ({decoder.returncode})')
    readable = json.loads((directory / 'capture' / 'capture.json').read_text())['readable']
    decoded = json.loads(out_file.read_text())
    metric_names = decoded.get('metrics') or list(fallback_metrics)
    cores_raw = decoded.get('cores') or []
    if len(cores_raw) != 40:
        raise RuntimeError('Unexpected decoded shader core count')

    readings = []
    for index in range(40):
        if not readable[index]:
            readings.append(None)
            continue
        entry = cores_raw[index]
        if entry == 'quiet':
            readings.append(quiet_core(metric_names))
            continue
        if not isinstance(entry, dict):
            readings.append(None)
            continue
        means = entry.get('means') or []
        peaks = entry.get('peaks') or []
        mins = entry.get('mins') or []
        maxs = entry.get('maxs') or []
        if len(means) != len(metric_names):
            readings.append(None)
            continue
        units = {key: None for key, _ in UNIT_SPECS}
        derived = {}
        for m_idx, name in enumerate(metric_names):
            mean_v = means[m_idx]
            peak_v = peaks[m_idx]
            min_v = mins[m_idx]
            max_v = maxs[m_idx]
            if (mean_v is None or peak_v is None or
                    not math.isfinite(mean_v) or not math.isfinite(peak_v)):
                derived[name] = None
                continue
            derived[name] = (mean_v, peak_v)
            unit_key = UNIT_NAMES.get(name)
            if unit_key is not None:
                if (min_v is not None and max_v is not None and
                        0 <= min_v <= max_v <= 1.05):
                    units[unit_key] = (min(100.0, mean_v * 100.0), min(100.0, peak_v * 100.0))
        if units.get('shader') is None and units.get('mxu') is None:
            readings.append(None)
            continue
        readings.append({'units': units, 'derived': derived})
    return metric_names, readings


def atomic_write_bytes(path, payload):
    tmp = path.with_suffix('.json.tmp')
    tmp.write_bytes(payload)
    os.replace(tmp, path)


def format_shader_payload(metric_names, readings, captured):
    units = {}
    complete = True
    for key, name in UNIT_SPECS:
        core_means = []
        core_peaks = []
        for core in readings:
            pair = core['units'].get(key) if core else None
            if pair is None:
                core_means.append(None)
                core_peaks.append(None)
            else:
                core_means.append(pair[0])
                core_peaks.append(pair[1])
        valid_means = [v for v in core_means if v is not None]
        valid_peaks = [v for v in core_peaks if v is not None]
        if len(valid_means) != 40:
            complete = False
        units[key] = {
            'name': name,
            'cores': core_means,
            'peaks': core_peaks,
            'mean': sum(valid_means) / len(valid_means) if valid_means else None,
            'peak': max(valid_peaks) if valid_peaks else None,
            'min': min(valid_means) if valid_means else None,
            'max': max(valid_means) if valid_means else None,
            'active_cores': sum(1 for v in valid_peaks if v >= 0.5),
            'readings': len(valid_means),
        }

    # Build chip-wide [mean, peak] summaries and full 40-core detail for all derived counters.
    all_names = list(metric_names)
    if not all_names:
        for core in readings:
            if core and core.get('derived'):
                all_names = list(core['derived'].keys())
                break
    derived_summary = {}
    derived_per_core = {}
    for name in sorted(all_names):
        c_means = []
        c_peaks = []
        for core in readings:
            pair = core['derived'].get(name) if core and core.get('derived') else None
            if pair is None:
                c_means.append(None)
                c_peaks.append(None)
            else:
                c_means.append(_round_val(pair[0]))
                c_peaks.append(_round_val(pair[1]))
        v_means = [v for v in c_means if v is not None]
        v_peaks = [v for v in c_peaks if v is not None]
        if not v_means:
            continue
        chip_mean = _round_val(sum(v_means) / len(v_means))
        chip_peak = _round_val(max(v_peaks))
        derived_summary[name] = [chip_mean, chip_peak]
        derived_per_core[name] = {
            'mean': chip_mean,
            'peak': chip_peak,
            'min': _round_val(min(v_means)),
            'max': _round_val(max(v_means)),
            'active_cores': sum(1 for v in v_peaks if v > 0),
            'readings': len(v_means),
            'cores': c_means,
            'peaks': c_peaks,
        }

    status = 'live' if complete else 'partial'
    per_core_obj = {
        'timestamp': captured,
        'window_ms': 10,
        'status': status,
        'units': units,
        'derived_schema': {
            'cores': '40-core time-weighted means',
            'peaks': '40-core burst peaks',
            'native_units': 'Apple GTShaderProfiler G17C B1 native units',
        },
        'derived': derived_per_core,
    }
    per_core_bytes = json.dumps(per_core_obj, separators=(',', ':'), allow_nan=False).encode()
    per_core_path = None
    try:
        atomic_write_bytes(PER_CORE_FILE, per_core_bytes)
        per_core_path = str(PER_CORE_FILE)
    except OSError:
        pass

    core_payload = {
        'values': units['shader']['cores'],
        'units': units,
        'derived': derived_summary,
        'derived_schema': '[mean,peak]',
        'per_core_path': per_core_path,
        'timestamp': captured,
        'window_ms': 10,
        'status': status,
    }
    return core_payload, per_core_bytes


def controller_value(directory):
    data = json.loads((directory / 'controller.json').read_text())
    read_bytes, write_bytes = data['read_bytes'], data['write_bytes']
    seconds, timestamp = data['seconds'], data['timestamp']
    if (type(read_bytes) is not int or type(write_bytes) is not int or
            min(read_bytes, write_bytes) < 0 or
            type(seconds) not in (int, float) or not math.isfinite(seconds) or not 0 < seconds <= 10 or
            type(timestamp) not in (int, float) or not math.isfinite(timestamp) or timestamp <= 0):
        raise ValueError('Invalid GPU controller interval')
    amc_gb_s = {}
    for name, raw in (data.get('amc_bytes') or {}).items():
        if isinstance(raw, int) and raw >= 0:
            amc_gb_s[name] = round(raw / seconds / 1e9, 4)
    amc_counters = {}
    for name, raw in (data.get('amc_counters') or {}).items():
        if isinstance(raw, int) and raw > 0:
            amc_counters[name] = raw
    return {
        'status': 'live',
        'source': SOURCE,
        'unit': 'GB/s',
        'read_gb_s': read_bytes / seconds / 1e9,
        'write_gb_s': write_bytes / seconds / 1e9,
        'seconds': seconds,
        'timestamp': timestamp,
        'amc': {
            'gb_s': amc_gb_s,
            'counters': amc_counters,
        },
    }


def wait_for_request():
    while not STOP.is_set():
        DEMAND.wait()
        with LOCK:
            if time.monotonic() - LAST_REQUEST < 5:
                return True
            DEMAND.clear()
    return False


def collect(kind):
    key = 'core' if kind == 'shader' else 'controller'
    held = [None] * 40
    known_metrics = []
    while not STOP.is_set():
        try:
            with tempfile.TemporaryDirectory(prefix=kind + '-', dir=STATE_DIRECTORY) as tmp:
                directory = Path(tmp)
                with Helper(directory, kind, stop=STOP) as helper:
                    # Keep the initialized helper; only collection follows demand.
                    while wait_for_request():
                        started = time.monotonic()
                        try:
                            helper.capture()
                        except CaptureError as error:
                            publish(key, {'status': 'unavailable', 'error': str(error)})
                            STOP.wait(1)
                            continue
                        captured = time.time()
                        if kind == 'shader':
                            metric_names, readings = decode_shader(directory, fallback_metrics=known_metrics)
                            if metric_names:
                                known_metrics = metric_names
                            # About one capture in 25 drops cores: no ring that window, or a
                            # repeated sample timestamp. Each core keeps its last measured
                            # reading for five seconds, the age readers already call stale.
                            for index, reading in enumerate(readings):
                                if reading is not None:
                                    held[index] = (reading, captured)
                                elif held[index] and captured - held[index][1] <= 5:
                                    readings[index] = held[index][0]
                            payload, per_core_bytes = format_shader_payload(known_metrics, readings, captured)
                            publish(key, payload, per_core_body=per_core_bytes)
                        else:
                            publish(key, controller_value(directory))
                        STOP.wait(max(0, 1 - (time.monotonic() - started)))
        except Exception as error:
            publish(key, {'status': 'unavailable', 'error': str(error)})
            STOP.wait(5)


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        global LAST_REQUEST
        if self.headers.get('Host') not in ('127.0.0.1:8766', 'localhost:8766'):
            self.send_error(403)
            return
        if self.path == '/api':
            with LOCK:
                LAST_REQUEST = time.monotonic()
                DEMAND.set()
                states = [value['status'] for value in STATE.values()]
                status = 'live' if all(value == 'live' for value in states) else 'partial'
                body = json.dumps({'status': status, **STATE}, allow_nan=False).encode()
        elif self.path == '/api/per-core':
            with LOCK:
                LAST_REQUEST = time.monotonic()
                DEMAND.set()
                body = PER_CORE_BODY
            if body is None:
                self.send_error(503)
                return
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def main():
    # Bind before starting either helper; another owner of :8766 is a real error.
    server = ThreadingHTTPServer(('127.0.0.1', 8766), Handler)
    # The port has one owner, so anything left here belongs to a killed run.
    shutil.rmtree(STATE_DIRECTORY, ignore_errors=True)
    STATE_DIRECTORY.mkdir(parents=True)
    workers = [threading.Thread(target=collect, args=(kind,)) for kind in ('shader', 'controller')]

    def shutdown(*_):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, shutdown)
    try:
        for worker in workers:
            worker.start()
        print('GPU bridge | http://127.0.0.1:8766/api', flush=True)
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        STOP.set()
        DEMAND.set()
        server.server_close()
        for worker in workers:
            worker.join()


if __name__ == '__main__':
    main()
