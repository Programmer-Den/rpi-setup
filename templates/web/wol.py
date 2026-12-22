#!/usr/bin/env python3
# Written by rpi-setup (tasks/web.sh): the Wake-on-LAN buttons of the start
# page. Re-run "sudo bash setup.sh web" instead of editing this file.
# "sudo rpi-setup-wol clear-passwords" removes the password of every device.
import hashlib, hmac, json, os, re, socket, socketserver, sys, threading, time
from http.server import BaseHTTPRequestHandler

STATE = os.environ.get('STATE_DIRECTORY', '/var/lib/rpi-setup-wol')
HIDDEN = os.path.join(STATE, 'hidden')
PASSWORDS = os.path.join(STATE, 'passwords')
MAC = re.compile(r'([0-9a-f]{2}:){5}[0-9a-f]{2}')
ROUNDS = 200000
SLOW = threading.Lock()  # wrong passwords wait their turn, 2 s each
HASHING = threading.BoundedSemaphore(2)  # a flood of passwords keeps cores free
SAVE = threading.Lock()


def known(mac):
    try:
        with open(LIST, encoding='utf-8') as f:
            return any(d.get('mac') == mac for d in json.load(f).get('devices', []))
    except (OSError, ValueError, AttributeError):
        return False


def wake(mac):
    packet = b'\xff' * 6 + bytes.fromhex(mac.replace(':', '')) * 16
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        s.sendto(packet, ('255.255.255.255', 9))


def read_lines(path):
    """Lines "mac" or "mac<TAB>value" of a state file, as a dict."""
    out = {}
    try:
        with open(path, encoding='utf-8') as f:
            for line in f:
                mac, _, value = line.rstrip('\n').partition('\t')
                if MAC.fullmatch(mac):
                    out[mac] = value
    except OSError:
        pass
    return out


def write_lines(path, items):
    tmp = path + '.tmp'
    with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), 'w', encoding='utf-8') as f:
        f.writelines(m + ('\t' + v if v else '') + '\n' for m, v in sorted(items.items()))
    os.replace(tmp, path)


def hash_password(password):
    salt = os.urandom(16)
    with HASHING:
        digest = hashlib.pbkdf2_hmac('sha256', password.encode(), salt, ROUNDS)
    return 'pbkdf2-sha256$%d$%s$%s' % (ROUNDS, salt.hex(), digest.hex())


def check_password(password, stored):
    try:
        _, rounds, salt, digest = stored.split('$')
        with HASHING:
            got = hashlib.pbkdf2_hmac('sha256', password.encode(), bytes.fromhex(salt), int(rounds))
    except ValueError:
        return False
    return hmac.compare_digest(got.hex(), digest)


class Handler(BaseHTTPRequestHandler):
    def address_string(self):
        return 'nginx'

    def reply(self, code, text):
        body = text.encode()
        self.send_response(code)
        self.send_header('Content-Type', 'text/plain; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        try:
            length = int(self.headers.get('Content-Length') or 0)
        except ValueError:
            return None
        if not 0 <= length <= 4096:
            return None
        try:
            data = json.loads(self.rfile.read(length) or b'{}')
        except ValueError:
            return None
        if not isinstance(data, dict):
            return None
        return {k: v if isinstance(v, str) else '' for k, v in data.items()}

    def password_ok(self, mac, data):
        stored = read_lines(PASSWORDS).get(mac)
        if not stored or check_password(data.get('password', ''), stored):
            return True
        with SLOW:
            time.sleep(2)
        self.log_message('wrong password for %s', mac)
        return False

    def do_POST(self):
        if self.headers.get('X-Wake') != '1':
            return self.reply(403, 'missing X-Wake header')
        parts = self.path.split('?')[0].strip('/').split('/') + ['']
        if parts[0] != 'wol' or not 3 <= len(parts) <= 4 or parts[2] not in ('', 'hide', 'show', 'password'):
            return self.reply(404, 'no such action')
        mac, action = parts[1].lower(), parts[2]
        data = self.body()
        if data is None:
            return self.reply(400, 'the body must be a small JSON object')
        hidden = read_lines(HIDDEN)
        if not MAC.fullmatch(mac) or not (known(mac) or (action == 'show' and mac in hidden)):
            return self.reply(404, 'not a device of the start page')
        try:
            if action in ('hide', 'show'):
                with SAVE:
                    hidden = read_lines(HIDDEN)
                    if action == 'hide':
                        hidden[mac] = ''
                    else:
                        hidden.pop(mac, None)
                    write_lines(HIDDEN, hidden)
                return self.reply(200, action)
            if not self.password_ok(mac, data):
                return self.reply(403, 'wrong password')
            if action == 'password':
                new = data.get('new', '')
                if new and not 4 <= len(new) <= 200:
                    return self.reply(400, 'the password needs 4 to 200 characters')
                with SAVE:
                    passwords = read_lines(PASSWORDS)
                    if new:
                        passwords[mac] = hash_password(new)
                    else:
                        passwords.pop(mac, None)
                    write_lines(PASSWORDS, passwords)
                self.log_message('password %s for %s', 'set' if new else 'removed', mac)
                return self.reply(200, 'password set' if new else 'password removed')
        except OSError as e:
            return self.reply(500, 'could not save: %s' % e)
        try:
            wake(mac)
        except OSError as e:
            return self.reply(500, 'could not send the packet: %s' % e)
        self.log_message('woke %s', mac)
        self.reply(200, 'sent')


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True


if sys.argv[1:] == ['clear-passwords']:
    count = len(read_lines(PASSWORDS))
    if os.path.exists(PASSWORDS):
        os.remove(PASSWORDS)
    print('Removed the password of %d device(s); every device can be woken without one again.' % count)
    sys.exit(0)
ADDR, LIST = sys.argv[1], sys.argv[2]
host, _, port = ADDR.rpartition(':')
server = Server((host, int(port)), Handler)
server.serve_forever()
