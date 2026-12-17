// Android (Waydroid) state, read without privileges, and the commands that
// change it. The counterpart of rpm_ostree.js for @WaydroidApp.

import Gio from 'gi://Gio';
import GLib from 'gi://GLib';

import { runCommandCapture } from './util.js';
import { formatTimestamp } from './rpm_ostree.js';

export const CONTROL = '/usr/libexec/borshevik/borshevik-waydroid';
export const UPDATE_TIMER = 'borshevik-waydroid-update.timer';

const STAMP = '/var/lib/borshevik/waydroid-installed';
// The scope systemd keeps while borshevik-waydroid installs, upgrades,
// configures or removes Android, described `borshevik-waydroid <operation>`.
const OPERATION_UNIT = 'borshevik-waydroid-operation.scope';
const OPERATIONS = ['install', 'upgrade', 'configure', 'remove'];
const RUNNING_STATES = ['active', 'activating', 'deactivating'];
const SYSTEMD = 'org.freedesktop.systemd1';
const SYSTEMD_PATH = '/org/freedesktop/systemd1';
const SYSTEMD_MANAGER = 'org.freedesktop.systemd1.Manager';
const SYSTEMD_UNIT = 'org.freedesktop.systemd1.Unit';
// systemd's object path for a unit: every character but a letter or a digit as _xx.
const OPERATION_UNIT_PATH = `${SYSTEMD_PATH}/unit/${OPERATION_UNIT.replace(/[^A-Za-z0-9]/g,
  (c) => `_${c.charCodeAt(0).toString(16).padStart(2, '0')}`)}`;
const WAYDROID_CFG = '/var/lib/waydroid/waydroid.cfg';
const CONFIG = '/usr/share/borshevik/waydroid/config/config.json';

function _readText(path) {
  try {
    const [ok, bytes] = GLib.file_get_contents(path);
    return ok ? new TextDecoder('utf-8').decode(bytes) : null;
  } catch (_e) {
    return null;
  }
}

// The only test of "Android is installed": the stamp borshevik-waydroid install
// writes last, holding the Android version it installed for.
export function isInstalled() {
  const text = _readText(STAMP);
  if (text === null)
    return { installed: false, version: null };
  return { installed: true, version: text.trim() || null };
}

// Follows the operation borshevik-waydroid runs, by systemd's signals on the
// system bus, and calls back with it — 'install', 'upgrade', 'configure' or
// 'remove' — or null: once as soon as it is known, then at every change, until
// the function it returns is called. systemd tells when an operation begins and
// when it ends, however it ends, so nothing is polled.
export function watchOperation(callback) {
  const bus = Gio.DBus.system;
  const cancellable = new Gio.Cancellable();
  let asked = 0; // the newest read, so that an older answer arriving late is dropped
  let last; // undefined until the first answer, which is always reported

  const call = (path, iface, method, args) => new Promise((resolve, reject) => {
    bus.call(SYSTEMD, path, iface, method, args, null, Gio.DBusCallFlags.NONE, -1, cancellable,
      (conn, res) => {
        try {
          resolve(conn.call_finish(res).deepUnpack());
        } catch (e) {
          reject(e);
        }
      });
  });

  // GetUnit, unlike a call on the unit's own path, loads nothing: a unit that
  // is not loaded is no operation, and asking must not load one.
  const read = async () => {
    const generation = ++asked;
    let operation = null;
    try {
      const [path] = await call(SYSTEMD_PATH, SYSTEMD_MANAGER, 'GetUnit',
        new GLib.Variant('(s)', [OPERATION_UNIT]));
      const [props] = await call(path, 'org.freedesktop.DBus.Properties', 'GetAll',
        new GLib.Variant('(s)', [SYSTEMD_UNIT]));
      const state = props.ActiveState?.unpack();
      const name = props.Description?.unpack().replace(/^borshevik-waydroid /, '');
      if (RUNNING_STATES.includes(state) && OPERATIONS.includes(name))
        operation = name;
    } catch (e) {
      if (cancellable.is_cancelled())
        return;
      if (Gio.DBusError.get_remote_error(e) !== 'org.freedesktop.systemd1.NoSuchUnit')
        logError(e, 'Reading the Android operation from systemd failed');
    }
    if (generation !== asked || cancellable.is_cancelled() || operation === last)
      return;
    last = operation;
    callback(operation);
  };

  const subscriptions = [
    bus.signal_subscribe(SYSTEMD, SYSTEMD_MANAGER, 'UnitNew', SYSTEMD_PATH, OPERATION_UNIT,
      Gio.DBusSignalFlags.NONE, () => read()),
    bus.signal_subscribe(SYSTEMD, SYSTEMD_MANAGER, 'UnitRemoved', SYSTEMD_PATH, OPERATION_UNIT,
      Gio.DBusSignalFlags.NONE, () => read()),
    bus.signal_subscribe(SYSTEMD, 'org.freedesktop.DBus.Properties', 'PropertiesChanged',
      OPERATION_UNIT_PATH, SYSTEMD_UNIT, Gio.DBusSignalFlags.NONE, () => read())
  ];
  // systemd sends its unit signals only once a client has subscribed; another
  // subscription of this connection makes this one fail, which changes nothing.
  call(SYSTEMD_PATH, SYSTEMD_MANAGER, 'Subscribe', null).catch(() => {}).finally(() => read());

  return () => {
    cancellable.cancel();
    for (const id of subscriptions)
      bus.signal_unsubscribe(id);
  };
}

// The installed images' build times, as waydroid.cfg records them — what
// `waydroid upgrade` itself compares against.
export function readImage() {
  const text = _readText(WAYDROID_CFG);
  if (text === null)
    return null;

  const values = {};
  let section = '';
  for (const raw of text.split('\n')) {
    const line = raw.trim();
    const header = line.match(/^\[(.+)\]$/);
    if (header) {
      section = header[1];
      continue;
    }
    if (section !== 'waydroid')
      continue;
    const kv = line.match(/^([^=]+?)\s*=\s*(.*)$/);
    if (kv)
      values[kv[1]] = kv[2];
  }

  const systemTime = Number(values.system_datetime) || null;
  const vendorTime = Number(values.vendor_datetime) || null;
  return {
    systemTime,
    vendorTime,
    systemBuilt: systemTime ? formatTimestamp(systemTime) : null,
    vendorBuilt: vendorTime ? formatTimestamp(vendorTime) : null
  };
}

// The system and vendor images this Borshevik approves, from config.json.
function _approvedImages() {
  const text = _readText(CONFIG);
  if (text === null)
    throw new Error(`${CONFIG}: cannot read`);
  const images = JSON.parse(text)?.images;
  if (!images?.system || !images?.vendor)
    throw new Error(`${CONFIG}: no approved images`);
  return images;
}

// Whether the configuration the booted Borshevik brings is not the one applied,
// as borshevik-waydroid config-status answers it to any user.
async function _configOutdated() {
  const res = await runCommandCapture([CONTROL, 'config-status']);
  const answer = (res.stdout || '').trim();
  if (!res.success || !['current', 'outdated', 'not-installed'].includes(answer))
    throw new Error(`config-status: ${(res.stderr || '').trim() || 'no answer'}`);
  return answer === 'outdated';
}

// Compares the installed images with the pair this Borshevik approves, read
// from config.json rather than through waydroid.cfg, which on a machine
// installed earlier may still name another channel. An image differing either
// way needs updating — the same test borshevik-waydroid upgrade acts on — and
// so does an outdated configuration, which the same upgrade applies with no
// download when the images are the approved ones.
export async function checkForUpdate(image) {
  const approved = _approvedImages();
  let available = false;
  let bytes = 0;
  const pairs = [
    [approved.system, image?.systemTime],
    [approved.vendor, image?.vendorTime]
  ];
  for (const [entry, installed] of pairs) {
    if (Number(entry.datetime) !== installed) {
      available = true;
      bytes += Number(entry.size) || 0;
    }
  }
  const configOutdated = await _configOutdated();
  return {
    available: available || configOutdated,
    images: available,
    configOutdated,
    downloadSize: available && bytes ? GLib.format_size(bytes) : null
  };
}

// Where this Android stands with Google, read by borshevik-waydroid under
// pkexec: the ID to register it with, and whether it has signed in to a Google
// account — the one sign registration went through. `notYet` when Android has
// not checked in with Google (exit status 3); `refused` when the password was
// not given.
export async function googleStatus() {
  const res = await runCommandCapture(['pkexec', CONTROL, 'google']);
  if (res.exitStatus === 126 || res.exitStatus === 127)
    return { refused: true };
  if (res.exitStatus === 3)
    return { notYet: true };
  if (!res.success)
    throw new Error((res.stderr || '').trim() || `google exited ${res.exitStatus}`);
  const values = {};
  for (const line of (res.stdout || '').split('\n')) {
    const kv = line.match(/^(\w+)=(.*)$/);
    if (kv)
      values[kv[1]] = kv[2].trim();
  }
  if (!values.android_id)
    throw new Error('no android_id in the answer');
  return { id: values.android_id, signedIn: values.google_account === 'yes' };
}

// Whether Android has signed in to Google, without privileges or a running
// Android: the flag Android writes into its own data the first time it sees a
// Google account, readable by the user it belongs to whatever their uid.
export function signedInLocally() {
  return GLib.file_test(GLib.build_filenamev([GLib.get_home_dir(),
    '.local/share/waydroid/data/borshevik/google-signed-in']), GLib.FileTest.EXISTS);
}

// Whether Android is running now — 'running', 'suspended' (the container
// frozen while Android sleeps) or 'stopped' — and, unless stopped, for how
// many seconds: the container's lxc-start process, whose age anyone can read.
export async function runtimeState() {
  let state = 'stopped';
  try {
    const res = await runCommandCapture(['waydroid', 'status']);
    const out = res.stdout || '';
    if (/^Session:\s*RUNNING/m.test(out))
      state = /^Container:\s*FROZEN/m.test(out) ? 'suspended' : 'running';
  } catch (_e) {
    return { state: 'stopped', uptime: null };
  }
  if (state === 'stopped')
    return { state, uptime: null };

  let uptime = null;
  try {
    const res = await runCommandCapture(['ps', '-eo', 'etimes=,args=']);
    for (const line of (res.stdout || '').split('\n')) {
      const m = line.trim().match(/^(\d+)\s+lxc-start -P \/var\/lib\/waydroid\/lxc\b/);
      if (m) {
        uptime = Number(m[1]);
        break;
      }
    }
  } catch (_e) {}
  return { state, uptime };
}

// Asked of borshevik-waydroid rather than worked out again, so the tab's
// warning and what install does always agree.
export async function hasHardwareRendering() {
  try {
    const res = await runCommandCapture([CONTROL, 'rendering']);
    return (res.stdout || '').trim() !== 'software';
  } catch (_e) {
    return true;
  }
}
