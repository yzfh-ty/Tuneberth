#!/usr/bin/env python3
"""Run the production player on the current Linux desktop with private data.

Requires an existing X11 GNOME/KDE session, Python dbus/GLib, PulseAudio tools,
gnome-keyring-daemon, Pillow, XComposite and xdotool. A unique Secret Service bus name forwards to
an isolated bus and empty test keyring; the desktop's real secrets service is
never replaced or read. Only generated audio enters the private music library.
Audio routes to an application-specific null sink without changing defaults.
"""

from __future__ import annotations

import argparse
from collections import Counter
import ctypes
import hashlib
import json
import math
import os
from pathlib import Path
import signal
import sqlite3
import struct
import subprocess
import sys
import tempfile
import threading
import time
import wave

sys.dont_write_bytecode = True
from linux_close_smoke import SmokeFailure, request_native_close, terminate_owned, wait_for_player


def run(arguments, *, env=None, check=True):
    return subprocess.run(arguments, env=env, text=True, capture_output=True, check=check)


def until(predicate, description, timeout=20):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.05)
    raise SmokeFailure('Timed out ' + description)


def activate_owned_window(window, pid, env):
    if int(run(['xdotool','getwindowpid',str(window)], env=env).stdout.strip()) != pid:
        raise SmokeFailure('The selected window no longer belongs to this player')
    run(['xdotool','windowactivate','--sync',str(window)], env=env)
    until(lambda: run(['xdotool','getactivewindow'], env=env).stdout.strip() == str(window),
          'activating the selected player window', timeout=5)
    return {key:int(value) for key,value in (
        line.split('=',1) for line in run(['xdotool','getwindowgeometry','--shell',str(window)], env=env).stdout.splitlines()
    ) if key in ('X','Y','WIDTH','HEIGHT')}


def capture_owned_window(window, pid, destination, env):
    """Read the selected window's own composite backing pixels, not the screen.

    XGetImage of a desktop rectangle can include a foreground notification or
    updater. GNOME's named window pixmap contains only this verified player.
    """
    from PIL import Image
    activate_owned_window(window, pid, env)
    xlib = ctypes.CDLL('libX11.so.6')
    composite = ctypes.CDLL('libXcomposite.so.1')
    xlib.XOpenDisplay.argtypes = [ctypes.c_char_p]
    xlib.XOpenDisplay.restype = ctypes.c_void_p
    xlib.XCloseDisplay.argtypes = [ctypes.c_void_p]
    composite.XCompositeNameWindowPixmap.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
    composite.XCompositeNameWindowPixmap.restype = ctypes.c_ulong
    xlib.XGetGeometry.argtypes = [ctypes.c_void_p,ctypes.c_ulong,ctypes.POINTER(ctypes.c_ulong),
        ctypes.POINTER(ctypes.c_int),ctypes.POINTER(ctypes.c_int),ctypes.POINTER(ctypes.c_uint),
        ctypes.POINTER(ctypes.c_uint),ctypes.POINTER(ctypes.c_uint),ctypes.POINTER(ctypes.c_uint)]
    xlib.XFreePixmap.argtypes = [ctypes.c_void_p,ctypes.c_ulong]
    class Visual(ctypes.Structure):
        _fields_ = [('ext_data',ctypes.c_void_p),('visualid',ctypes.c_ulong),('visual_class',ctypes.c_int),
            ('red_mask',ctypes.c_ulong),('green_mask',ctypes.c_ulong),('blue_mask',ctypes.c_ulong),
            ('bits_per_rgb',ctypes.c_int),('map_entries',ctypes.c_int)]
    class Attributes(ctypes.Structure):
        _fields_ = [(name,ctypes.c_int) for name in ('x','y','width','height','border_width','depth')] + [
            ('visual',ctypes.POINTER(Visual)),('root',ctypes.c_ulong),('window_class',ctypes.c_int),
            ('bit_gravity',ctypes.c_int),('win_gravity',ctypes.c_int),('backing_store',ctypes.c_int),
            ('backing_planes',ctypes.c_ulong),('backing_pixel',ctypes.c_ulong),('save_under',ctypes.c_int),
            ('colormap',ctypes.c_ulong),('map_installed',ctypes.c_int),('map_state',ctypes.c_int),
            ('all_event_masks',ctypes.c_long),('your_event_mask',ctypes.c_long),('do_not_propagate_mask',ctypes.c_long),
            ('override_redirect',ctypes.c_int),('screen',ctypes.c_void_p)]
    xlib.XGetWindowAttributes.argtypes = [ctypes.c_void_p,ctypes.c_ulong,ctypes.POINTER(Attributes)]
    class XImage(ctypes.Structure):
        _fields_ = [('width',ctypes.c_int),('height',ctypes.c_int),('xoffset',ctypes.c_int),
            ('format',ctypes.c_int),('data',ctypes.c_void_p),('byte_order',ctypes.c_int),
            ('bitmap_unit',ctypes.c_int),('bitmap_bit_order',ctypes.c_int),('bitmap_pad',ctypes.c_int),
            ('depth',ctypes.c_int),('bytes_per_line',ctypes.c_int),('bits_per_pixel',ctypes.c_int),
            ('red_mask',ctypes.c_ulong),('green_mask',ctypes.c_ulong),('blue_mask',ctypes.c_ulong)]
    xlib.XGetImage.argtypes = [ctypes.c_void_p,ctypes.c_ulong,ctypes.c_int,ctypes.c_int,
        ctypes.c_uint,ctypes.c_uint,ctypes.c_ulong,ctypes.c_int]
    xlib.XGetImage.restype = ctypes.POINTER(XImage)
    xlib.XDestroyImage.argtypes = [ctypes.POINTER(XImage)]
    display = xlib.XOpenDisplay(env['DISPLAY'].encode())
    if not display:
        raise SmokeFailure('The player display could not be opened')
    pixmap = 0
    image = None
    try:
        pixmap = composite.XCompositeNameWindowPixmap(display, window)
        root = ctypes.c_ulong(); x = ctypes.c_int(); y = ctypes.c_int()
        width = ctypes.c_uint(); height = ctypes.c_uint(); border = ctypes.c_uint(); depth = ctypes.c_uint()
        if not pixmap or not xlib.XGetGeometry(display,pixmap,ctypes.byref(root),ctypes.byref(x),ctypes.byref(y),
            ctypes.byref(width),ctypes.byref(height),ctypes.byref(border),ctypes.byref(depth)):
            raise SmokeFailure('The player composite image was unavailable')
        if not 1 <= width.value <= 8192 or not 1 <= height.value <= 8192 or width.value * height.value > 16_000_000:
            raise SmokeFailure('The player image dimensions are invalid')
        image = xlib.XGetImage(display,pixmap,0,0,width.value,height.value,ctypes.c_ulong(-1).value,2)
        if not image:
            raise SmokeFailure('The player image could not be read')
        value = image.contents
        attributes = Attributes()
        if not xlib.XGetWindowAttributes(display,window,ctypes.byref(attributes)) or not attributes.visual:
            raise SmokeFailure('The selected player visual was unavailable')
        visual = attributes.visual.contents
        pixel_format = (value.bits_per_pixel,value.byte_order,visual.red_mask,visual.green_mask,visual.blue_mask)
        if pixel_format != (32,0,0xff0000,0xff00,0xff):
            raise SmokeFailure('The player image has an unsupported pixel format: ' + str(pixel_format))
        raw = ctypes.string_at(value.data,value.bytes_per_line * value.height)
        picture = Image.frombytes('RGB',(value.width,value.height),raw,'raw','BGRX',value.bytes_per_line,1)
        picture.save(destination)
        destination.chmod(0o600)
        return {'width':value.width,'height':value.height,'capture':'owned XComposite pixmap'}
    finally:
        if image:
            xlib.XDestroyImage(image)
        if pixmap:
            xlib.XFreePixmap(display,pixmap)
        xlib.XCloseDisplay(display)


def pulse_defaults():
    info = json.loads(run(['pactl','--format=json','info']).stdout)
    return (info['default_sink_name'],info['default_source_name'])


def create_private_sink(name, defaults):
    sinks = json.loads(run(['pactl','--format=json','list','sinks']).stdout)
    current = next((row for row in sinks if row['name'] == defaults[0]), None)
    if current is None:
        raise SmokeFailure('The desktop default sink could not be confirmed')
    if 'module-null-sink' in current.get('driver',''):
        # module-always-sink removes its Dummy when a new ordinary sink is
        # registered. A filter keeps that master/default in place throughout.
        arguments = ['module-remap-sink','master=' + defaults[0],'sink_name=' + name,
            'rate=48000','channels=2','remix=no','sink_properties=device.description=TuneberthSmoke']
        kind = 'private filter of existing silent Dummy'
    else:
        arguments = ['module-null-sink','sink_name=' + name,'rate=48000','channels=2',
            'sink_properties=device.description=TuneberthSmoke']
        kind = 'private null sink'
    module = int(run(['pactl','load-module',*arguments]).stdout.strip())
    if pulse_defaults() != defaults:
        run(['pactl','unload-module',str(module)], check=False)
        raise SmokeFailure('Private test audio registration changed desktop defaults')
    return module, kind


def remove_private_sink(module, name):
    rows = [line.split('\t') for line in run(['pactl','list','short','modules']).stdout.splitlines()]
    current = next((row for row in rows if int(row[0]) == module),None)
    if current is not None:
        if len(current) < 3 or current[1] not in ('module-null-sink','module-remap-sink') or ('sink_name=' + name) not in current[2].split():
            raise SmokeFailure('The test audio module no longer has its original identity')
        run(['pactl','unload-module',str(module)])
    until(lambda: not any(row['name'] == name for row in json.loads(run(['pactl','--format=json','list','sinks']).stdout)),
          'removing the private audio sink',timeout=5)


def pcm_rms(sink, pid, env, defaults):
    sinks = json.loads(run(['pactl','--format=json','list','sinks']).stdout)
    index = next((row['index'] for row in sinks if row['name'] == sink), None)
    if index is None:
        raise SmokeFailure('The private test sink vanished')
    def verify_streams():
        if pulse_defaults() != defaults:
            raise SmokeFailure('Desktop defaults changed during audio validation')
        rows = json.loads(run(['pactl','--format=json','list','sink-inputs']).stdout)
        own = [row for row in rows if row['sink'] == index]
        if not own or any(str(row.get('properties',{}).get('application.process.id','')) != str(pid) for row in own):
            raise SmokeFailure('The private audio sink is not exclusive to this player')
    verify_streams()
    capture = subprocess.Popen(['parec','--device=' + sink + '.monitor','--raw','--rate=48000',
        '--channels=2','--format=s16le','--latency-msec=20','--process-time-msec=20'], env=env,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    recorded = bytearray()
    def collect():
        while len(recorded) < 1024 * 1024:
            block = capture.stdout.read(4096)
            if not block:
                break
            recorded.extend(block)
    reader = threading.Thread(target=collect,daemon=True)
    reader.start()
    try:
        # Only this process's private sink is sampled, and raw audio is never
        # persisted. The reported level verifies actual output, not an echo.
        deadline = time.monotonic() + 3
        while len(recorded) < 19200 and time.monotonic() < deadline:
            verify_streams()
            if capture.poll() is not None:
                break
            time.sleep(0.05)
        if capture.poll() is None:
            os.killpg(capture.pid,signal.SIGTERM)
        capture.wait(timeout=5)
        reader.join(timeout=5)
        raw = bytes(recorded)
        failure = capture.stderr.read(4096).decode(errors='replace').strip()
        verify_streams()
    finally:
        terminate_owned(capture)
        capture.stdout.close()
        capture.stderr.close()
    raw = raw[:len(raw) - len(raw) % 2]
    samples = struct.unpack('<' + 'h' * (len(raw)//2),raw)
    if len(samples) < 4800:
        raise SmokeFailure('The private audio capture was too short: ' + failure)
    return math.sqrt(sum(value*value for value in samples)/len(samples))


def verify_mpris_options(properties, controls, prefs, sink, pid, env, defaults, evidence):
    import dbus
    interface = 'org.mpris.MediaPlayer2.Player'
    changed_properties = set()
    def changed(name, values, invalidated):
        if str(name) == interface:
            changed_properties.update(map(str,values))
            changed_properties.update(map(str,invalidated))
            evidence['propertyChangeSignals'] = sorted(changed_properties)
    subscription = properties.connect_to_signal('PropertiesChanged',changed)
    def preference_values():
        try:
            return json.loads(prefs.read_text(encoding='utf-8'))
        except (OSError,ValueError):
            return {}
    def effective_volume():
        values = preference_values()
        return 0.0 if values.get('flutter.tuneberth.playback.muted',False) else float(values.get('flutter.tuneberth.playback.volume',0.7))
    levels = []
    evidence['volumeAndActualOutput'] = levels
    for volume in (0.25,0.75,0.0,0.6):
        properties.Set(interface,'Volume',dbus.Double(volume))
        until(lambda: abs(float(properties.Get(interface,'Volume')) - volume) < 1e-6,
              'confirming MPRIS volume')
        if abs(float(properties.GetAll(interface)['Volume']) - volume) > 1e-6:
            raise SmokeFailure('MPRIS GetAll volume differs from its actual getter')
        until(lambda: abs(effective_volume() - volume) < 1e-6,'confirming persisted application volume')
        time.sleep(0.15)
        levels.append({'volume':volume,'rms':pcm_rms(sink,pid,env,defaults)})
    if not levels[1]['rms'] > max(100, levels[0]['rms'] * 2) or levels[2]['rms'] > 20 or levels[3]['rms'] < 100:
        raise SmokeFailure('MPRIS volume/mute did not control actual private audio output')
    evidence['actualVolumeOutputVerified'] = True
    properties.Set(interface,'Volume',dbus.Double(-1.0))
    until(lambda: abs(float(properties.Get(interface,'Volume'))) < 1e-6,'clamping negative MPRIS volume')
    until(lambda: abs(effective_volume()) < 1e-6,'persisting negative-volume silence')
    properties.Set(interface,'Volume',dbus.Double(0.6))
    until(lambda: abs(float(properties.Get(interface,'Volume')) - 0.6) < 1e-6,'restoring valid volume')
    for invalid in (float('nan'),float('inf')):
        try:
            properties.Set(interface,'Volume',dbus.Double(invalid))
        except dbus.DBusException as error:
            if error.get_dbus_name() != 'org.freedesktop.DBus.Error.InvalidArgs':
                raise SmokeFailure('MPRIS used a nonstandard invalid-volume error') from error
        else:
            raise SmokeFailure('MPRIS accepted invalid volume')
        if abs(float(properties.Get(interface,'Volume')) - 0.6) > 1e-6:
            raise SmokeFailure('Invalid volume changed application state')
    properties.Set(interface,'Volume',dbus.Double(1.5))
    until(lambda: abs(float(properties.Get(interface,'Volume')) - 1.0) < 1e-6,'clamping high volume')
    until(lambda: abs(effective_volume() - 1.0) < 1e-6,'persisting clamped volume')
    properties.Set(interface,'Volume',dbus.Double(0.6))
    modes = []
    evidence['loopShuffleModes'] = modes
    mappings = [('None',False,'sequence'),('Playlist',False,'repeatAll'),('Track',False,'repeatOne'),
                ('None',True,'shuffleOnce'),('Playlist',True,'shuffle'),('Track',True,'shuffleRepeatOne')]
    for loop, shuffle, expected in mappings:
        properties.Set(interface,'LoopStatus',dbus.String(loop))
        properties.Set(interface,'Shuffle',dbus.Boolean(shuffle))
        until(lambda: str(properties.Get(interface,'LoopStatus')) == loop and bool(properties.Get(interface,'Shuffle')) == shuffle,
              'confirming MPRIS loop/shuffle state')
        all_values = properties.GetAll(interface)
        if str(all_values['LoopStatus']) != loop or bool(all_values['Shuffle']) != shuffle:
            raise SmokeFailure('MPRIS GetAll loop/shuffle differs from the current getters')
        until(lambda: preference_values().get('flutter.tuneberth.playback.mode') == expected,
              'confirming actual persisted playback mode')
        modes.append({'loop':loop,'shuffle':shuffle,'mode':expected})
    try:
        properties.Set(interface,'LoopStatus',dbus.String('Invalid'))
    except dbus.DBusException as error:
        if error.get_dbus_name() != 'org.freedesktop.DBus.Error.InvalidArgs':
            raise SmokeFailure('MPRIS used a nonstandard loop-status error') from error
    else:
        raise SmokeFailure('MPRIS accepted an invalid loop status')
    evidence['invalidValuesRejected'] = True
    properties.Set(interface,'LoopStatus',dbus.String('None'))
    properties.Set(interface,'Shuffle',dbus.Boolean(False))
    # The loop property must drive actual playback, not merely persist a label.
    metadata = properties.Get(interface,'Metadata')
    first_title = str(metadata['xesam:title'])
    properties.Set(interface,'LoopStatus',dbus.String('Track'))
    first_length = int(metadata['mpris:length'])
    evidence['seekRequests'] = [{'trackId':str(metadata['mpris:trackid']),
        'callerType':type(metadata['mpris:trackid']).__name__,'durationMicroseconds':first_length,
        'canSeek':bool(properties.Get(interface,'CanSeek')),
        'positionBeforeMicroseconds':int(properties.Get(interface,'Position')),
        'requestedPositionMicroseconds':first_length - 2_000_000}]
    controls.SetPosition(metadata['mpris:trackid'],dbus.Int64(first_length - 2_000_000))
    until(lambda: int(properties.Get(interface,'Position')) >= first_length - 2_200_000,
          'observing the requested near-end seek')
    evidence['seekRequests'][-1]['observedPositionMicroseconds'] = int(properties.Get(interface,'Position'))
    until(lambda: str(properties.Get(interface,'PlaybackStatus')) == 'Playing'
          and str(properties.Get(interface,'Metadata')['xesam:title']) == first_title
          and int(properties.Get(interface,'Position')) < 2_000_000,
          'repeating the same audio at EOF')
    evidence['actualEofBehavior'] = {'trackRepeat':first_title,'trackRepeatVerified':True}
    properties.Set(interface,'LoopStatus',dbus.String('None'))
    controls.Next()
    until(lambda: str(properties.Get(interface,'Metadata')['xesam:title']) != first_title,
          'advancing to the last selected track')
    until(lambda: bool(properties.Get(interface,'CanSeek')),'waiting for the new track seek capability')
    last = properties.Get(interface,'Metadata')
    last_title = str(last['xesam:title'])
    last_length = int(last['mpris:length'])
    evidence['seekRequests'].append({'trackId':str(last['mpris:trackid']),
        'callerType':type(last['mpris:trackid']).__name__,'durationMicroseconds':last_length,
        'canSeek':bool(properties.Get(interface,'CanSeek')),
        'requestedPositionMicroseconds':last_length - 2_000_000})
    controls.SetPosition(last['mpris:trackid'],dbus.Int64(last_length - 2_000_000))
    until(lambda: int(properties.Get(interface,'Position')) >= last_length - 2_200_000,
          'observing the last-track near-end seek')
    evidence['seekRequests'][-1]['observedPositionMicroseconds'] = int(properties.Get(interface,'Position'))
    time.sleep(2.2)
    until(lambda: str(properties.Get(interface,'PlaybackStatus')) != 'Playing'
          and str(properties.Get(interface,'Metadata')['xesam:title']) == last_title,
          'stopping the last audio without looping')
    controls.Play()
    until(lambda: str(properties.Get(interface,'PlaybackStatus')) == 'Playing','resuming after EOF validation')
    until(lambda: {'Volume','LoopStatus','Shuffle'} <= changed_properties,
          'receiving actual MPRIS settings change signals')
    evidence['actualEofBehavior'].update({'sequenceStop':last_title,'sequenceStopVerified':True})
    evidence['propertyChangeSignals'] = sorted(changed_properties)
    subscription.remove()
    return {'volumeAndActualOutput':levels,'loopShuffleModes':modes,'invalidValuesRejected':True,
            'actualEofBehavior':{'trackRepeat':first_title,'sequenceStop':last_title},
            'propertyChangeSignals':sorted(changed_properties)}


def artifact_hashes(binary):
    files = [binary,binary.parent / 'lib/libapp.so',binary.parent / 'lib/libflutter_linux_gtk.so']
    values = {}
    for path in files:
        digest = hashlib.sha256()
        with path.open('rb') as stream:
            for block in iter(lambda:stream.read(1024*1024), b''):
                digest.update(block)
        values[str(path)] = digest.hexdigest()
    return values


class PrivateSecrets:
    """Forward the Secret Service wire protocol without inspecting its values.

    One private caller connection preserves the native DH session's ownership;
    replies and object paths are forwarded unchanged. The public alias accepts
    only the selected application PID (and this probe), not unrelated clients.
    """

    def __init__(self, work, real_address):
        self.real = self.private = self.loop = self.thread = None
        self.bus_process = self.keyring_process = None
        self.pending = {}
        self.original_real_owner = None
        self.closed = False
        try:
            self._initialize(work, real_address)
        except Exception:
            self.close()
            raise

    def _initialize(self, work, real_address):
        import dbus
        import dbus.lowlevel as low
        import dbus.mainloop.glib
        from gi.repository import GLib
        dbus.mainloop.glib.threads_init()
        dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
        self.dbus, self.low = dbus, low
        self.expected_pid = None
        self.allowed_pids = {os.getpid()}
        self.counts = Counter()
        self.pending = {}
        self.sequence = 0
        self.closed = False
        self.name = f'org.tuneberth.SmokeSecrets.p{os.getpid()}'
        self.bus_process = subprocess.Popen(
            ['dbus-daemon', '--session', '--nofork', '--print-address=1', '--print-pid=1'],
            stdout=subprocess.PIPE, stderr=(work / 'private-bus.log').open('wb'), start_new_session=True,
        )
        self.private_address = self.bus_process.stdout.readline().decode().strip()
        self.bus_process.stdout.readline()
        key_env = dict(os.environ, DBUS_SESSION_BUS_ADDRESS=self.private_address)
        for key, leaf in [('XDG_DATA_HOME','data'), ('XDG_CONFIG_HOME','config'), ('XDG_CACHE_HOME','cache'), ('XDG_RUNTIME_DIR','runtime')]:
            path = work / 'secrets' / leaf
            path.mkdir(parents=True, mode=0o700, exist_ok=True)
            key_env[key] = str(path)
        (work / 'secrets/data/keyrings').mkdir()
        key_env.pop('GNOME_KEYRING_PID', None)
        control = work / 'secrets/runtime/keyring'
        key_env['GNOME_KEYRING_CONTROL'] = str(control)
        self.keyring_process = subprocess.Popen(
            ['gnome-keyring-daemon', '--foreground', '--unlock', '--components=secrets', '--control-directory=' + str(control)],
            env=key_env, stdin=subprocess.PIPE, stdout=(work / 'private-keyring.log').open('wb'),
            stderr=subprocess.STDOUT, start_new_session=True,
        )
        self.keyring_process.stdin.write(b'\n')
        self.keyring_process.stdin.close()
        self.private = dbus.bus.BusConnection(self.private_address)
        self.real = dbus.bus.BusConnection(real_address)
        self.original_real_owner = self.real.get_name_owner('org.freedesktop.secrets')
        def private_owner():
            try:
                return self.private.get_name_owner('org.freedesktop.secrets')
            except dbus.DBusException:
                return None
        self.private_owner = until(private_owner, 'starting the private keyring')
        self.private.add_match_string("type='signal',sender='org.freedesktop.secrets'")
        self.private.add_message_filter(self._private_signal)
        self.real.add_message_filter(self._request)
        if self.real.request_name(self.name, dbus.bus.NAME_FLAG_DO_NOT_QUEUE) != dbus.bus.REQUEST_NAME_REPLY_PRIMARY_OWNER:
            raise SmokeFailure('The private Secret Service alias was not acquired')
        self.loop = GLib.MainLoop()
        self.thread = threading.Thread(target=self.loop.run, daemon=True)
        self.thread.start()

    def _request(self, connection, message):
        if message.get_type() != self.low.MESSAGE_TYPE_METHOD_CALL or message.get_destination() not in (self.name, self.real.get_unique_name()):
            return self.low.HANDLER_RESULT_NOT_YET_HANDLED
        try:
            pid = self.pid_for(message.get_sender())
            if pid not in self.allowed_pids and pid != self.expected_pid:
                response = self.low.ErrorMessage(message, 'org.freedesktop.DBus.Error.AccessDenied', 'This private service is restricted to its test player')
                self.real.send_message(response)
                return self.low.HANDLER_RESULT_HANDLED
            self.counts[message.get_interface() + '.' + message.get_member()] += 1
            forwarded = self.low.MethodCallMessage('org.freedesktop.secrets', message.get_path(), message.get_interface(), message.get_member())
            forwarded.append(*message.get_args_list(byte_arrays=True), signature=message.get_signature())
            self.sequence += 1
            number = self.sequence
            def completed(reply):
                self.pending.pop(number, None)
                if self.closed:
                    return
                if reply.get_type() == self.low.MESSAGE_TYPE_ERROR:
                    values = reply.get_args_list()
                    response = self.low.ErrorMessage(message, reply.get_error_name(), str(values[0]) if values else 'Private Secret Service failed')
                else:
                    response = self.low.MethodReturnMessage(message)
                    response.append(*reply.get_args_list(byte_arrays=True), signature=reply.get_signature())
                self.real.send_message(response)
            self.pending[number] = self.private.send_message_with_reply(forwarded, completed, timeout_s=15, require_main_loop=True)
        except Exception:
            self.real.send_message(self.low.ErrorMessage(message, 'org.freedesktop.DBus.Error.Failed', 'The private forwarding operation failed'))
        return self.low.HANDLER_RESULT_HANDLED

    def _private_signal(self, connection, message):
        if message.get_type() == self.low.MESSAGE_TYPE_SIGNAL and message.get_sender() == self.private_owner:
            forwarded = self.low.SignalMessage(message.get_path(), message.get_interface(), message.get_member())
            forwarded.append(*message.get_args_list(byte_arrays=True), signature=message.get_signature())
            self.real.send_message(forwarded)
        return self.low.HANDLER_RESULT_NOT_YET_HANDLED

    def pid_for(self, service):
        return int(self.real.call_blocking('org.freedesktop.DBus', '/org/freedesktop/DBus',
                                          'org.freedesktop.DBus', 'GetConnectionUnixProcessID',
                                          's', (service,)))

    def close(self):
        self.closed = True
        for pending in list(self.pending.values()):
            pending.cancel()
        self.pending.clear()
        failure = None
        try:
            if self.real is not None:
                if self.original_real_owner is not None and self.real.get_name_owner('org.freedesktop.secrets') != self.original_real_owner:
                    failure = SmokeFailure('The desktop Secret Service owner unexpectedly changed')
                self.real.release_name(self.name)
                self.real.close()
            if self.private is not None:
                self.private.close()
            if self.loop is not None:
                self.loop.quit()
            if self.thread is not None:
                self.thread.join(timeout=5)
        finally:
            terminate_owned(self.keyring_process)
            terminate_owned(self.bus_process)
        if failure is not None:
            raise failure


def app_environment(work, secrets, sink, desktop_env):
    env = dict(desktop_env)
    for key, leaf in [('XDG_DATA_HOME','data'), ('XDG_CONFIG_HOME','config'), ('XDG_CACHE_HOME','cache'), ('XDG_STATE_HOME','state')]:
        path = work / leaf
        path.mkdir(mode=0o700)
        env[key] = str(path)
    # XDG_RUNTIME_DIR remains the actual desktop's directory for PulseAudio.
    env['SECRET_SERVICE_BUS_NAME'] = secrets.name
    env['PULSE_SINK'] = sink
    return env


def generate_audio(path, frequency):
    samples = bytes().join(struct.pack('<h', int(6000 * math.sin(2 * math.pi * frequency * i / 16000))) for i in range(16000))
    with wave.open(str(path), 'wb') as output:
        output.setparams((1, 2, 16000, 0, 'NONE', 'not compressed'))
        for _ in range(300):
            output.writeframesraw(samples)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('--display',default=os.environ.get('DISPLAY'),help='current X11 display (otherwise DISPLAY)')
    parser.add_argument('--xauthority',default=os.environ.get('XAUTHORITY'),help='current X11 authority path (otherwise XAUTHORITY/default Xlib lookup)')
    parser.add_argument('--require-mpris-options', action='store_true', help='require actual volume, loop and shuffle control')
    args = parser.parse_args()
    args.binary = args.binary.resolve(strict=True)
    if not args.display:
        parser.error('Specify the current X11 display with DISPLAY or --display')
    desktop_env = dict(os.environ,DISPLAY=args.display)
    if args.xauthority:
        desktop_env['XAUTHORITY'] = args.xauthority
    real_address = os.environ.get('DBUS_SESSION_BUS_ADDRESS')
    if not real_address:
        parser.error('An actual desktop session bus is required')
    def cancelled(signum, frame):
        raise SmokeFailure('Desktop validation was cancelled; owned resources will be closed')
    signal.signal(signal.SIGTERM,cancelled)
    signal.signal(signal.SIGINT,cancelled)
    work = Path(tempfile.mkdtemp(prefix='tb-real-'))
    work.chmod(0o700)
    report = {'work': str(work), 'binary': str(args.binary), 'status': 'running', 'steps': [], 'artifactSha256':artifact_hashes(args.binary)}
    print('Real desktop test data: ' + str(work), flush=True)
    player = None
    proxy = None
    module = None
    focus = None
    try:
        proxy = PrivateSecrets(work, real_address)
        bus = proxy.real
        if any(str(name).startswith('org.mpris.MediaPlayer2.tuneberth') for name in bus.list_names()):
            raise SmokeFailure('An existing Tuneberth media service belongs to the desktop; do not replace it')
        defaults = pulse_defaults()
        sink = f'tuneberth_smoke_{os.getpid()}'
        module, audio_kind = create_private_sink(sink,defaults)
        report['audioIsolation'] = {'kind':audio_kind,'defaults':defaults,'sink':sink}
        env = app_environment(work, proxy, sink,desktop_env)
        focus_result = run(['xdotool','getwindowfocus'], env=env, check=False)
        focus = focus_result.stdout.strip() if focus_result.returncode == 0 else None
        audio = work / 'Tone 440.wav'
        second = work / 'Tone 660.wav'
        generate_audio(audio, 440)
        generate_audio(second, 660)
        app_data = work / 'data' / 'de.tyverse.tuneberth'
        app_data.mkdir(parents=True)
        (app_data / 'shared_preferences.json').write_text(json.dumps({'flutter.tuneberth.desktop.close_to_tray': True}), encoding='utf-8')
        log = (work / 'player.log').open('wb')
        player = subprocess.Popen([str(args.binary), str(audio), str(second)], cwd=args.binary.parent, env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        proxy.expected_pid = player.pid
        endpoint, window, actual_data, token = wait_for_player(player, work, 45)
        if actual_data != app_data:
            raise SmokeFailure('The player used a non-private data directory')
        def selected_tracks():
            try:
                with sqlite3.connect(app_data / 'tuneberth_library.db') as database:
                    rows = database.execute('SELECT id,file_path FROM music_track').fetchall()
                    if len(rows) == 2 and {row[1] for row in rows} == {str(audio),str(second)}:
                        return {row[1]:row[0] for row in rows}
                    if len(rows) > 2 or any(row[1] not in (str(audio),str(second)) for row in rows):
                        raise SmokeFailure('The private catalog contains non-selected files')
            except sqlite3.OperationalError:
                return None
        tracks = until(selected_tracks, 'importing exactly the selected audio')
        first_id = tracks[str(audio)]
        report['steps'].append({'step':'privatePlayerReady','pid':player.pid,'window':window,'firstTrack':first_id})
        import dbus
        def owned_media():
            for name in bus.list_names():
                if str(name).startswith('org.mpris.MediaPlayer2.tuneberth') and proxy.pid_for(name) == player.pid:
                    return str(name)
            return None
        media_name = until(owned_media, 'publishing the current player MPRIS')
        media = bus.get_object(media_name,'/org/mpris/MediaPlayer2')
        report['mprisService'] = media_name
        properties = dbus.Interface(media, 'org.freedesktop.DBus.Properties')
        controls = dbus.Interface(media, 'org.mpris.MediaPlayer2.Player')
        until(lambda: str(properties.Get('org.mpris.MediaPlayer2.Player','PlaybackStatus')) == 'Playing', 'observing real-session playback')
        watcher = bus.get_object('org.kde.StatusNotifierWatcher','/StatusNotifierWatcher')
        watcher_properties = dbus.Interface(watcher, 'org.freedesktop.DBus.Properties')
        report['desktop'] = {'hostRegistered': bool(watcher_properties.Get('org.kde.StatusNotifierWatcher','IsStatusNotifierHostRegistered')), 'session':os.environ.get('XDG_CURRENT_DESKTOP','GNOME'), 'display':env['DISPLAY']}
        def own_item():
            for address in watcher_properties.Get('org.kde.StatusNotifierWatcher','RegisteredStatusNotifierItems'):
                service, _, rest = str(address).partition('/')
                try:
                    if proxy.pid_for(service) == player.pid:
                        return (service, '/' + rest if rest else '/StatusNotifierItem')
                except dbus.DBusException:
                    pass
            return None
        service, path = until(own_item, 'registering with the actual desktop tray')
        item = bus.get_object(service, path)
        item_controls = dbus.Interface(item, 'org.kde.StatusNotifierItem')
        report['steps'].append({'step':'realDesktopTray','service':service,'path':path})
        print(f'Player PID {player.pid}; SNI {service}; MPRIS {media_name}; window {window}', flush=True)
        level = pcm_rms(sink,player.pid,env,defaults)
        if level < 100:
            raise SmokeFailure('The selected player did not produce private audio output')
        report['steps'].append({'step':'actualPrivateAudio','rms':level,'exclusivePlayerPid':player.pid})
        geometry = activate_owned_window(window,player.pid,env)
        time.sleep(0.5)
        report['beforeControlsScreenshot'] = str(work / 'player-before-controls.png')
        report['beforeControlsImage'] = capture_owned_window(window,player.pid,work / 'player-before-controls.png',env)
        # Focus outside editable fields and buttons; their Space semantics are
        # intentionally preserved by PlaybackShortcuts.
        run(['xdotool','mousemove','--window',str(window),str(int(geometry['WIDTH']*.45)),'76','click','1'], env=env)
        activate_owned_window(window,player.pid,env)
        run(['xdotool','key','--clearmodifiers','space'], env=env)
        until(lambda: str(properties.Get('org.mpris.MediaPlayer2.Player','PlaybackStatus')) == 'Paused', 'pausing with the desktop shortcut')
        run(['xdotool','key','--clearmodifiers','space'], env=env)
        until(lambda: str(properties.Get('org.mpris.MediaPlayer2.Player','PlaybackStatus')) == 'Playing', 'resuming with the desktop shortcut')
        if pulse_defaults() != defaults:
            raise SmokeFailure('Desktop audio defaults changed during keyboard validation')
        report['steps'].append({'step':'spaceShortcut','pauseResume':'passed'})
        request_native_close(window)
        until(lambda: run(['xdotool','search','--onlyvisible','--pid',str(player.pid)], env=env, check=False).returncode != 0, 'hiding through the actual tray')
        before = int(properties.Get('org.mpris.MediaPlayer2.Player','Position'))
        time.sleep(0.3)
        after = int(properties.Get('org.mpris.MediaPlayer2.Player','Position'))
        if after <= before:
            raise SmokeFailure('Playback did not progress while hidden')
        item_controls.Activate(0,0)
        until(lambda: run(['xdotool','search','--onlyvisible','--all','--pid',str(player.pid),'--name','听泊 · Tuneberth'], env=env, check=False).returncode == 0, 'restoring from the actual tray')
        if pulse_defaults() != defaults:
            raise SmokeFailure('Desktop audio defaults changed while hidden')
        report['steps'].append({'step':'realTrayHideRestore','positionBefore':before,'positionAfter':after})
        controls.Pause()
        until(lambda: str(properties.Get('org.mpris.MediaPlayer2.Player','PlaybackStatus')) == 'Paused', 'pausing with real MPRIS')
        controls.Play()
        until(lambda: str(properties.Get('org.mpris.MediaPlayer2.Player','PlaybackStatus')) == 'Playing', 'playing with real MPRIS')
        report['steps'].append({'step':'realMprisControls','pauseResume':'passed'})
        if args.require_mpris_options:
            report['mprisOptionsEvidence'] = {}
            options = verify_mpris_options(properties,controls,app_data / 'shared_preferences.json',sink,player.pid,env,defaults,report['mprisOptionsEvidence'])
            report['steps'].append({'step':'realMprisOptions',**options})
        screenshot = work / 'player-window.png'
        time.sleep(0.5)
        report['screenshotImage'] = capture_owned_window(window,player.pid,screenshot,env)
        report['screenshot'] = str(screenshot)
        item_properties = dbus.Interface(item, 'org.freedesktop.DBus.Properties')
        menu_path = item_properties.Get('org.kde.StatusNotifierItem','Menu')
        menu = dbus.Interface(bus.get_object(service,menu_path),'com.canonical.dbusmenu')
        def exit_id(node):
            identifier, values, children = node
            if str(values.get('label','')) == '退出听泊':
                return int(identifier)
            for child in children:
                found = exit_id(child)
                if found is not None:
                    return found
            return None
        target = exit_id(menu.GetLayout(0,-1,[])[1])
        if target is None:
            raise SmokeFailure('The actual player tray has no explicit exit action')
        menu.Event(target,'clicked',dbus.Int32(0,variant_level=1),dbus.UInt32(0))
        code = player.wait(timeout=30)
        if code != 0 or endpoint.exists():
            raise SmokeFailure('Explicit desktop exit did not release its endpoint')
        with sqlite3.connect(app_data / 'tuneberth_library.db') as database:
            if database.execute('PRAGMA integrity_check').fetchall() != [('ok',)]:
                raise SmokeFailure('The private catalog failed integrity checking')
            if len(database.execute('SELECT id FROM music_track').fetchall()) != 2:
                raise SmokeFailure('The selected file order/import did not retain two independent files')
        report['steps'].append({'step':'nativeTrayExit','exitCode':code,'endpointRemoved':True,'sqliteIntegrity':'ok'})
        report['secretCalls'] = dict(proxy.counts)
        if not proxy.counts:
            raise SmokeFailure('No private secret-service requests were observed; isolation was not proved')
        if artifact_hashes(args.binary) != report['artifactSha256']:
            raise SmokeFailure('The selected production binary changed during validation')
        report['status'] = 'passed'
        return 0
    except Exception as error:
        report['status'] = 'failed'
        report['error'] = str(error)
        print('FAIL: ' + str(error), file=sys.stderr, flush=True)
        return 1
    finally:
        # A second cancellation must not interrupt teardown of the private
        # player/keyring/module after the first one was already acknowledged.
        signal.signal(signal.SIGTERM,signal.SIG_IGN)
        signal.signal(signal.SIGINT,signal.SIG_IGN)
        terminate_owned(player)
        if proxy is not None:
            report['secretCalls'] = dict(proxy.counts)
            try:
                proxy.close()
                report['realSecretServiceUnchanged'] = True
            except Exception as error:
                report['cleanupError'] = str(error)
                report['status'] = 'failed'
        if module is not None:
            try:
                remove_private_sink(module,sink)
                report['testAudioModuleRemoved'] = True
                report['audioDefaultsUnchanged'] = pulse_defaults() == defaults
                if not report['audioDefaultsUnchanged']:
                    raise SmokeFailure('The desktop audio defaults changed')
            except Exception as error:
                report['status'] = 'failed'
                report['cleanupError'] = str(error)
        if focus:
            run(['xdotool','windowactivate',focus], env=desktop_env,check=False)
        (work / 'report.json').write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
        print('Report: ' + str(work / 'report.json'), flush=True)
        if report['status'] != 'passed':
            if report.get('cleanupError'):
                print('FAIL: ' + report['cleanupError'],file=sys.stderr,flush=True)
            return 1
        print('PASS: real desktop controls and private data validation',flush=True)


if __name__ == '__main__':
    raise SystemExit(main())
