#!/usr/bin/env python3
"""Measure production crossfade decks through one private PulseAudio monitor.

The Dart opt-in probe uses real libmpv players created by NativePlaybackAudio,
its composite DSP transaction owner, CrossfadePlaybackEngine and SAF FD leases.
This tool records the *common sink monitor*: it never merges per-player files.

Requires Linux, Python 3, Flutter, dbus-run-session, pulseaudio, pactl and parec. No desktop or
hardware sound device is used. The HTTP server and Android document provider
are protocol fixtures; the provider returns real libc file descriptors.

Run from any directory:
  python3 tool/crossfade_pcm_smoke.py --output-dir tmp/validation/crossfade-pcm

Every invocation keeps a new diagnostic directory. The global Tuneberth
validation flock is acquired internally; do not wrap this tool in the same lock.
"""
from __future__ import annotations

import argparse
import array
import fcntl
import json
import math
import os
from pathlib import Path
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time
import wave

RATE = 48000
CHANNELS = 1
FREQUENCIES = (480.0, 1440.0)
WINDOW = RATE // 10
LOCK = Path('/tmp/tuneberth-validation.lock')
ENVIRONMENT = 'TUNEBERTH_NATIVE_CROSSFADE_PROBE_DIR'


class ProbeFailure(RuntimeError):
    pass


def write_json(path: Path, value) -> None:
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')


def positive(value: str) -> float:
    number = float(value)
    if not 0 < number <= 900:
        raise argparse.ArgumentTypeError('must be greater than 0 and at most 900 seconds')
    return number


def parser() -> argparse.ArgumentParser:
    result = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    result.add_argument('--output-dir', type=Path, help='parent directory for a new private diagnostic directory')
    result.add_argument('--timeout', type=positive, default=240, help='Flutter native-probe timeout, including compilation (default: 240)')
    result.add_argument('--lock-timeout', type=positive, default=240, help='wait for exclusive Flutter validation cache access (default: 240)')
    result.add_argument('--session', action='store_true', help=argparse.SUPPRESS)
    return result


def terminate(process: subprocess.Popen | None, timeout: float = 5) -> None:
    if process is None or process.poll() is not None:
        return
    try:
        os.killpg(process.pid, signal.SIGTERM)
        process.wait(timeout=timeout)
    except ProcessLookupError:
        process.wait()
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        process.wait(timeout=5)


def fixture(path: Path, frequency: float) -> None:
    samples = array.array('h', (round(8192 * math.sin(2 * math.pi * frequency * i / RATE)) for i in range(RATE * 8)))
    if sys.byteorder != 'little':
        samples.byteswap()
    with wave.open(str(path), 'wb') as stream:
        stream.setnchannels(CHANNELS)
        stream.setsampwidth(2)
        stream.setframerate(RATE)
        stream.writeframes(samples.tobytes())


def acquire_lock(stream, timeout: float) -> None:
    deadline = time.monotonic() + timeout
    while True:
        try:
            fcntl.flock(stream.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            return
        except BlockingIOError:
            if time.monotonic() >= deadline:
                raise ProbeFailure('the Flutter validation lock is busy; no native test was started')
            time.sleep(0.1)


def pulse_ready(process: subprocess.Popen, env: dict[str, str], sink: str) -> None:
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise ProbeFailure(f'private PulseAudio exited during setup: {process.returncode}')
        try:
            result = subprocess.run(['pactl', 'list', 'short', 'sinks'], env=env, capture_output=True, text=True, timeout=2)
            if result.returncode == 0 and any(sink == line.split('\t')[1] for line in result.stdout.splitlines() if '\t' in line):
                for target in ('sink', 'source'):
                    name = sink if target == 'sink' else sink + '.monitor'
                    subprocess.run(['pactl', f'set-{target}-volume', name, '100%'], env=env, check=True, capture_output=True, timeout=2)
                return
        except (subprocess.TimeoutExpired, subprocess.CalledProcessError):
            pass
        time.sleep(0.1)
    raise ProbeFailure('private common PulseAudio sink did not become ready')


def tone_amplitude(samples, start: int, frequency: float) -> float:
    window = samples[start:start + WINDOW]
    if len(window) != WINDOW:
        raise ProbeFailure('PCM analysis window was truncated')
    coefficient = 2 * math.cos(2 * math.pi * frequency / RATE)
    first = second = 0.0
    for sample in window:
        current = sample + coefficient * first - second
        second, first = first, current
    power = max(0.0, first * first + second * second - coefficient * first * second)
    return 2 * math.sqrt(power) / WINDOW / 32768


def windows(samples, first: int, last: int) -> list[dict]:
    first = max(0, first)
    last = min(len(samples), last)
    if last - first < WINDOW:
        raise ProbeFailure(f'not enough common PCM to analyze interval [{first}, {last}]')
    return [{'sample': offset, 'a': tone_amplitude(samples, offset, FREQUENCIES[0]),
             'b': tone_amplitude(samples, offset, FREQUENCIES[1])}
            for offset in range(first, last - WINDOW + 1, WINDOW)]


def median(values: list[dict], key: str) -> float:
    return statistics.median(row[key] for row in values)


def assert_pcm(condition: bool, reason: str) -> None:
    if not condition:
        raise ProbeFailure(reason)


def analyze(work: Path) -> dict:
    native = json.loads((work / 'native-result.json').read_text(encoding='utf-8'))
    if native.get('status') != 'passed' or native.get('productionFactory') != 'NativePlaybackAudio' or native.get('realPlayers') is not True:
        raise ProbeFailure('the real production-deck probe did not complete successfully')
    raw = (work / 'capture.s16le').read_bytes()
    if len(raw) % 2:
        raise ProbeFailure('common monitor ended in a partial PCM sample')
    samples = array.array('h')
    samples.frombytes(raw)
    if sys.byteorder != 'little':
        samples.byteswap()
    events = native.get('events', [])
    by_scenario = {}
    for event in events:
        by_scenario.setdefault(event['scenario'], {}).setdefault(event['event'], []).append(event)
    delay = lambda seconds: round(seconds * RATE)
    results = []
    spectrum = []
    for scenario in ('local', 'http', 'fd'):
        timeline = by_scenario.get(scenario, {})
        def mark(event):
            rows = timeline.get(event, [])
            if len(rows) != 1:
                raise ProbeFailure(f'{scenario}: missing or repeated {event} stage')
            return int(rows[0]['captureSample'])
        baseline = windows(samples, mark('single-start') + delay(.25), mark('single-end') - delay(.05))
        a_reference = median(baseline, 'a')
        assert_pcm(a_reference > .01, f'{scenario}: the primary tone did not reach the common sink')
        assert_pcm(median(baseline, 'b') < max(.002, a_reference * .025), f'{scenario}: standby tone leaked before playback')
        b_only = windows(samples, mark('tail-ended') + delay(.2), mark('b-only-end') - delay(.05))
        b_reference = median(b_only, 'b')
        assert_pcm(b_reference > .01, f'{scenario}: the incoming tone never reached full common output')
        assert_pcm(median(b_only, 'a') < max(.002, b_reference * .035), f'{scenario}: outgoing audio survived its tail boundary')
        early = windows(samples, mark('fade-start') + delay(.2), mark('pause-request') - delay(.1))
        late = windows(samples, mark('tail-ended') - delay(.65), mark('tail-ended') - delay(.2))
        resumed = windows(samples, mark('resumed') + delay(.2), mark('tail-ended') - delay(.1))
        early_a, early_b = median(early, 'a'), median(early, 'b')
        late_a, late_b = median(late, 'a'), median(late, 'b')
        assert_pcm(early_a > late_a * 1.4, f'{scenario}: outgoing common-output amplitude did not fade down')
        assert_pcm(late_b > early_b * 1.4, f'{scenario}: incoming common-output amplitude did not fade up')
        overlapped = [row for row in early + resumed if row['a'] > a_reference * .06 and row['b'] > b_reference * .06]
        assert_pcm(len(overlapped) >= 3, f'{scenario}: independent players never produced both frequencies on the same sink')
        silence = windows(samples, mark('paused') + delay(.45), mark('resume-request') - delay(.1))
        quiet_limit = max(.0015, max(a_reference, b_reference) * .035)
        assert_pcm(max(median(silence, 'a'), median(silence, 'b')) < quiet_limit,
                   f'{scenario}: pause did not silence both real output owners')
        assert_pcm(any(row['a'] > a_reference * .06 and row['b'] > b_reference * .06 for row in resumed),
                   f'{scenario}: resume did not continue real overlap')
        results.append({'scenario': scenario, 'commonMixedOutput': True, 'primaryAmplitude': a_reference,
                        'incomingAmplitude': b_reference, 'early': {'a': early_a, 'b': early_b},
                        'late': {'a': late_a, 'b': late_b}, 'overlapWindows': len(overlapped),
                        'pausedAmplitude': {'a': median(silence, 'a'), 'b': median(silence, 'b')},
                        'pauseResumeVerified': True})
        spectrum.extend({'scenario': scenario, 'interval': interval, **row}
                        for interval, rows in (('baseline', baseline), ('early', early), ('resumed', resumed), ('late', late), ('bOnly', b_only), ('paused', silence))
                        for row in rows)
    cancelled = by_scenario.get('fd-cancel', {})
    cancelled_start = cancelled['cancel-request'][0]['captureSample']
    cancelled_end = cancelled['cancel-observed'][0]['captureSample']
    cancel_pcm = windows(samples, cancelled_start + delay(.2), cancelled_end - delay(.05))
    assert_pcm(median(cancel_pcm, 'a') > .01 and median(cancel_pcm, 'b') < .002,
               'cancelled FD standby leaked audio or stopped its unrelated primary')
    revocation = by_scenario.get('http-revoke', {})
    mixed = windows(samples, revocation['fade-start'][0]['captureSample'] + delay(.2), revocation['revoke-request'][0]['captureSample'] - delay(.1))
    assert_pcm(any(row['a'] > .004 and row['b'] > .004 for row in mixed), 'HTTP revoke did not exercise two real active decks')
    quiet = windows(samples, revocation['revoked'][0]['captureSample'] + delay(.5), revocation['revoke-observed'][0]['captureSample'] - delay(.05))
    assert_pcm(max(median(quiet, 'a'), median(quiet, 'b')) < .0025, 'revoked account audio continued on the common output')
    closed = [event for event in events if event['event'] == 'fd-close']
    assert_pcm(len(closed) >= 4 and all(event.get('retiredBeforeClose') is True for event in closed), 'real FD lifetime retirement was not verified')
    assert_pcm(not any(event['event'] == 'emergency-fd-close' for event in events), 'FD cleanup required an unconfirmed emergency close')
    write_json(work / 'spectrum-windows.json', spectrum)
    return {'status': 'passed', 'sampleRate': RATE, 'channels': CHANNELS, 'pcmSamples': len(samples),
            'frequenciesHz': FREQUENCIES, 'source': 'one private PulseAudio null-sink monitor',
            'individualOutputsSynthesized': False, 'overlaps': results,
            'cancelledDescriptorSilent': True, 'accountRevocationSilent': True,
            'retiredRealDescriptorLeases': len(closed), 'http': native['http'],
            'hardwareOutputVerified': False, 'real115Verified': False, 'realAndroidProviderVerified': False}


def main() -> int:
    args = parser().parse_args()
    if not sys.platform.startswith('linux'):
        parser().error('this probe currently requires Linux')
    needed = ('flutter', 'dbus-run-session', 'pulseaudio', 'pactl', 'parec')
    missing = [name for name in needed if shutil.which(name) is None]
    if missing:
        parser().error('missing tools: ' + ', '.join(missing))
    if not args.session:
        # PulseAudio also owns org.PulseAudio1 on its session bus. A new socket
        # alone cannot isolate it from an already running desktop server.
        command = ['dbus-run-session', '--', sys.executable, str(Path(__file__).resolve()),
                   *sys.argv[1:], '--session']
        session = None
        try:
            session = subprocess.Popen(command, start_new_session=True)
            return session.wait(timeout=args.timeout + args.lock_timeout + 30)
        except (KeyboardInterrupt, subprocess.TimeoutExpired):
            print('FAIL: isolated PCM session interrupted or timed out.', file=sys.stderr, flush=True)
            return 130
        finally:
            terminate(session, timeout=20)
    if args.output_dir is not None:
        args.output_dir = args.output_dir.resolve()
        args.output_dir.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix='tuneberth-crossfade-pcm-', dir=args.output_dir))
    work.chmod(0o700)
    # Unix socket names stay short even when the requested report path is long.
    runtime = Path(tempfile.mkdtemp(prefix='tuneberth-pulse-'))
    runtime.chmod(0o700)
    root = Path(__file__).resolve().parent.parent
    env = os.environ.copy()
    sink = 'tuneberth_crossfade_probe'
    for name in ('config', 'data', 'state', 'cache'):
        (work / name).mkdir(mode=0o700)
    env.update({'XDG_RUNTIME_DIR': str(runtime), 'XDG_CONFIG_HOME': str(work / 'config'),
                'XDG_DATA_HOME': str(work / 'data'), 'XDG_STATE_HOME': str(work / 'state'),
                'XDG_CACHE_HOME': str(work / 'cache'), 'PULSE_SERVER': 'unix:' + str(runtime / 'native'),
                'PULSE_SINK': sink, 'PULSE_SOURCE': sink + '.monitor', 'PULSE_LATENCY_MSEC': '30',
                ENVIRONMENT: str(work)})
    config = work / 'pulse.conf'
    config.write_text(f'load-module module-native-protocol-unix socket={runtime}/native auth-anonymous=1\n'
                      f'load-module module-null-sink sink_name={sink} rate={RATE} channels=1 format=s16le\n'
                      f'set-default-sink {sink}\nset-default-source {sink}.monitor\n')
    fixture(work / 'a.wav', FREQUENCIES[0])
    fixture(work / 'b.wav', FREQUENCIES[1])
    report = {'status': 'running', 'workDirectory': str(work)}
    pulse = recorder = test = None
    streams = []
    lock = LOCK.open('a+b')
    print('Private common-output PCM probe:', work, flush=True)
    try:
        acquire_lock(lock, args.lock_timeout)
        pulse_log = (work / 'pulse.log').open('wb'); streams.append(pulse_log)
        pulse = subprocess.Popen(['pulseaudio', '--daemonize=no', '--exit-idle-time=-1', '--use-pid-file=no',
                                  '--disable-shm=yes', '--log-target=stderr', '-nF', str(config)],
                                 env=env, stdout=pulse_log, stderr=subprocess.STDOUT, start_new_session=True)
        pulse_ready(pulse, env, sink)
        pcm = (work / 'capture.s16le').open('wb'); streams.append(pcm)
        record_log = (work / 'parec.log').open('wb'); streams.append(record_log)
        recorder = subprocess.Popen(['parec', '--device=' + sink + '.monitor', '--format=s16le',
                                     '--rate=' + str(RATE), '--channels=1', '--raw', '--latency-msec=30'],
                                    env=env, stdout=pcm, stderr=record_log, start_new_session=True)
        time.sleep(.2)
        if recorder.poll() is not None:
            raise ProbeFailure('common sink monitor recorder exited during setup')
        test_log = (work / 'flutter-test.log').open('wb'); streams.append(test_log)
        command = ['flutter', 'test', '--no-pub', '--concurrency=1', 'test/native_crossfade_pcm_probe_test.dart']
        write_json(work / 'invocation.json', {'command': command, 'cwd': str(root), 'privateSink': sink,
                                            'privateSocket': str(runtime / 'native'), 'timeoutSeconds': args.timeout})
        test = subprocess.Popen(command, cwd=root, env=env, stdout=test_log, stderr=subprocess.STDOUT, start_new_session=True)
        code = test.wait(timeout=args.timeout)
        if code != 0:
            raise ProbeFailure(f'production native probe failed with exit code {code}; see flutter-test.log')
        time.sleep(.25)
        terminate(recorder); recorder = None
        pcm.flush()
        report = analyze(work)
        print('PASS: real shared PCM overlap, fade, pause/resume and resource boundaries verified.', flush=True)
        return 0
    except (ProbeFailure, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        report = {'status': 'failed', 'error': str(error), 'hardwareOutputVerified': False,
                  'real115Verified': False, 'realAndroidProviderVerified': False}
        print('FAIL:', error, file=sys.stderr, flush=True)
        return 1
    except KeyboardInterrupt:
        report = {'status': 'interrupted'}
        return 130
    finally:
        terminate(test)
        terminate(recorder)
        terminate(pulse)
        for stream in streams:
            stream.close()
        lock.close()
        write_json(work / 'report.json', report)
        # Audio/configuration/report data are retained; only the short-lived
        # private socket directory is removed after its owned server has exited.
        shutil.rmtree(runtime, ignore_errors=True)
        print('Diagnostics retained in', work, flush=True)


if __name__ == '__main__':
    def interrupted(signum, frame):
        # Both the outer session wrapper and inner worker clean up their exact
        # owned processes on termination, including detached native players.
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupted)
    raise SystemExit(main())
