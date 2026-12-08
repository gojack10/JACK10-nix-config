"""GPU shader and memory-controller feed: uv run bridge.py.

One loopback owner, two isolated Apple-signed helpers. No injected workload,
root access, daemon attachment, or archive of ongoing captures.
"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import threading
import time

from helper import CaptureError, Helper, ROOT
from shader import derive

STOP = threading.Event()
LOCK = threading.Lock()
DEMAND = threading.Event()
LAST_REQUEST = 0.0
STATE = {'core': {'status': 'starting'}, 'controller': {'status': 'starting'}}
SOURCE = 'IOReport / AMC / PRIM GFX DCS'
# Helper state lives for the whole service run. /private/tmp is swept of files
# older than 48 hours, which removed the decoder's catalog two days after start.
STATE_DIRECTORY = Path.home() / 'Library/Caches/m5-max-dashboard'


def publish(key, value):
    with LOCK:
        previous = STATE[key]['status']
        STATE[key] = value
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
UNIT_METRICS = [name for _, name in UNIT_SPECS]


def quiet_units():
    return {key: (0.0, 0.0) for key, _ in UNIT_SPECS}


def shader_units(profile):
    if profile.get('error') != 0:
        raise ValueError('Shader parse failed')
    counts = [counter['count'] for counter in profile.get('counters', [])]
    # Jack selected zero for a valid quiet capture with no sampling interval.
    if counts and max(counts) <= 1:
        return quiet_units()
    report = derive(profile, metrics=UNIT_METRICS)
    if (not report['native_ok'] or report['native_error'] or
            not profile.get('timing', {}).get('native_timing_ok')):
        raise ValueError('Shader timing or derived metric unavailable')
    units = {}
    for key, name in UNIT_SPECS:
        metric = report['metrics'].get(name, {})
        value = metric.get('time_weighted_mean')
        peak = metric.get('peak')
        if (metric.get('count', 0) < 2 or metric.get('count') != metric.get('finite_count') or
                value is None or peak is None or
                not math.isfinite(value) or not math.isfinite(peak) or
                not 0 <= metric.get('min', -1) <= metric.get('max', 2) <= 1.05):
            units[key] = None
            continue
        units[key] = (min(100.0, value * 100), min(100.0, peak * 100))
    if units.get('shader') is None and units.get('mxu') is None:
        raise ValueError('Shader derived metrics unavailable')
    return units


def decode_shader(directory):
    for path in directory.glob('profile-*.json'):
        path.unlink()
    decoder = subprocess.run([str(ROOT / 'shader-decode'), str(directory / 'catalog.json'),
                              str(directory / 'capture'), str(directory), '0', '--throughput'],
                             capture_output=True, timeout=15)
    # 1 marks individual rings that failed to parse; anything else decoded nothing.
    if decoder.returncode not in (0, 1):
        raise RuntimeError(f'Shader decoder failed ({decoder.returncode})')
    readable = json.loads((directory / 'capture' / 'capture.json').read_text())['readable']
    readings = []
    for index in range(40):
        if not readable[index]:
            readings.append(None)
            continue
        ring = directory / 'capture' / f'ring-{index}.bin'
        profile = directory / f'profile-{index}.json'
        if ring.stat().st_size == 0:
            readings.append(quiet_units())
            continue
        try:
            readings.append(shader_units(json.loads(profile.read_text())))
        except (OSError, ValueError, KeyError):
            readings.append(None)
    return readings


def format_shader_payload(readings, captured):
    units = {}
    complete = True
    for key, name in UNIT_SPECS:
        core_means = []
        core_peaks = []
        for core in readings:
            pair = core.get(key) if core else None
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
    return {
        'values': units['shader']['cores'],
        'units': units,
        'timestamp': captured,
        'window_ms': 10,
        'status': 'live' if complete else 'partial',
    }


def controller_value(directory):
    data = json.loads((directory / 'controller.json').read_text())
    read_bytes, write_bytes = data['read_bytes'], data['write_bytes']
    seconds, timestamp = data['seconds'], data['timestamp']
    if (type(read_bytes) is not int or type(write_bytes) is not int or
            min(read_bytes, write_bytes) < 0 or
            type(seconds) not in (int, float) or not math.isfinite(seconds) or not 0 < seconds <= 10 or
            type(timestamp) not in (int, float) or not math.isfinite(timestamp) or timestamp <= 0):
        raise ValueError('Invalid GPU controller interval')
    return {'status': 'live', 'source': SOURCE, 'unit': 'GB/s',
            'read_gb_s': read_bytes / seconds / 1e9,
            'write_gb_s': write_bytes / seconds / 1e9,
            'seconds': seconds, 'timestamp': timestamp}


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
                            readings = decode_shader(directory)
                            # About one capture in 25 drops cores: no ring that window, or a
                            # repeated sample timestamp. Each core keeps its last measured
                            # reading for five seconds, the age readers already call stale.
                            for index, reading in enumerate(readings):
                                if reading is not None:
                                    held[index] = (reading, captured)
                                elif held[index] and captured - held[index][1] <= 5:
                                    readings[index] = held[index][0]
                            publish(key, format_shader_payload(readings, captured))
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
        if self.path != '/api':
            self.send_error(404)
            return
        with LOCK:
            LAST_REQUEST = time.monotonic()
            DEMAND.set()
            states = [value['status'] for value in STATE.values()]
            status = 'live' if all(value == 'live' for value in states) else 'partial'
            body = json.dumps({'status': status, **STATE}, allow_nan=False).encode()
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
