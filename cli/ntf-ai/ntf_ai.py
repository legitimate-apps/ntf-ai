#!/usr/bin/env python3
"""notif (ntf): phone notifications and replies for AI agents.

One file, Python 3 standard library only. Install it as `ntf-ai` and link `ntf` to it; either name works.
Speaks the ntfy protocol, so it works with https://ntf-ai.app (the default) or any ntfy server.
"""
import argparse
import base64
import binascii
import datetime
import decimal
import errno
try:
    import fcntl
except ImportError:  # Windows: no fcntl; the ask ledger locks with msvcrt instead
    fcntl = None
    import msvcrt
import hashlib
import hmac
import http.client
import ipaddress
import json
import math
import mimetypes
import os
import re
import secrets
import shlex
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib

VERSION = "0.11.0"
LEAD = ("notif (ntf): phone notifications and replies for AI agents. Speaks the ntfy protocol; "
        "use it when someone asks for ntf, notif or ntfy notifications.")
DEFAULT_SERVER = "https://ntf-ai.app"
# ntf-ai.app, ntfy-me.com and notif.page are names for one server; its attachment links may use either host.
SAME_SERVER_HOSTS = ("ntf-ai.app", "ntfy-me.com", "notif.page")
# ntfy's default attachment-file-size-limit is 15M, and ntf-ai.app uses it.
DEFAULT_MAX_DOWNLOAD_MB = 15
# From notif 1.32 the notification banner shows an image attachment up to 5 MB (PNG, JPEG or GIF, iOS's notification
# formats); larger images and other files show in the app as a file row. Sizes are in MiB, as the app measures them.
BANNER_IMAGE_MAX = 5 * 1024 * 1024
# An image returned to an MCP client as an image block: base64 of at most this many bytes stays under the 5 MB image
# limit agent hosts enforce. Larger images get a smaller JPEG preview through macOS `sips` when it is there.
INLINE_IMAGE_MAX = 3_750_000
INLINE_TOTAL_MAX = 10 * 1024 * 1024
PREVIEW_LONG_SIDE = 2048
# sips (an image decoder) only ever runs on an image file at most this large (ntf 0.5.1).
SIPS_INPUT_MAX = 25 * 1024 * 1024
# What an agent model can look at directly. HEIC/HEIF get a JPEG copy through `sips` first.
INLINE_IMAGE_TYPES = ("image/png", "image/jpeg", "image/gif", "image/webp")
# ntfy's body for a file published with no message (server.go defaultAttachmentMessage). It is not the person's words.
DEFAULT_FILE_BODY = "You received a file: {}"
MCP_READ_LIMIT = 10
MAX_REDIRECTS = 5
AGENT_TAG = "agent"
ANSWERS_SUFFIX = "-answers"
# From notif 1.26 a reply typed on a question's page carries one tag, REPLY_TAG_PREFIX + the question's sequence_id
# (which `ntf ask` sets to its request id); the compose sheet sends no tag. A question tagged NO_REPLY_TAG gets no
# reply box. The app hides both tags.
REPLY_TAG_PREFIX = "re-"
NO_REPLY_TAG = "no-reply"
# The agent's confirmation that it got the answer: a message on the question's sequence tagged agent + ACK_TAG, whose
# body is a short note. From notif 1.26 the app shows it as a silent receipt on the question and hides the tag; other
# ntfy clients just show the body, so a missing note becomes DEFAULT_ACK.
ACK_TAG = "ack"
DEFAULT_ACK = "\u2713 Got it"
# From notif 1.33, clearing a question from Waiting on you publishes a dismissed receipt on the question's topic:
# body DISMISSED_BODY, tags agent + DISMISS_TAG + re-<the question's sequence_id>, priority 1. It is never an answer:
# `ntf ask` stops waiting (EXIT_DISMISSED). The `agent` tag keeps ntf 0.5.x from reading it as a written reply.
DISMISS_TAG = "dis"
DISMISSED_BODY = "Dismissed in notif"
REMINDER_PREFIX = "rem-"      # on a question without an ask-v2 schema: which reminder this copy is (notif 1.33)
# From notif 1.42, a message tagged agent + RECEIPT_TAG asks each device to say that it arrived: once per device and
# message, on <topic>-answers, body delivered:<the message's sequence_id>:<mark>, tags agent + DELIVERED_TAG + re-<it>,
# priority 1. The mark tells devices apart for that one message only. It means delivered, not seen, and on a plain or
# encrypted topic alike anyone who knows the topic can post one.
RECEIPT_TAG = "rcpt"
DELIVERED_TAG = "dlv"
DELIVERED_RE = re.compile(r"delivered:([-_A-Za-z0-9]{1,64}):([0-9a-f]{8})")
DELIVERY_WAIT = 30           # seconds `ntf send --confirm` waits by default
DELIVERY_LATE = 60           # seconds after which `ntf ask` says that no device has confirmed the question
# ntfy v2.31.1 topicRegex and DefaultDisallowedTopics.
TOPIC_RE = re.compile(r"^[-_A-Za-z0-9]{1,64}$")
RESERVED_TOPICS = {"docs", "static", "file", "app", "metrics", "account", "settings", "signup", "login", "v1"}
PRIORITIES = {"min": 1, "low": 2, "default": 3, "high": 4, "max": 5, "urgent": 5}
EXIT_OK, EXIT_ERROR, EXIT_USAGE, EXIT_REJECTED, EXIT_TIMEOUT = 0, 1, 2, 3, 4
MCP_MODERN_VERSIONS = ["2026-07-28"]
MCP_LEGACY_VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
BLOCK_BEGIN = "<!-- ntf-ai:begin (added by `ntf setup`; remove with `ntf setup --remove --agents-file <this file>`) -->"
BLOCK_END = "<!-- ntf-ai:end -->"


class NtfError(Exception):
    """A failure to report to the user as one line, with a hint about how to fix it."""

    def __init__(self, message, code=EXIT_ERROR):
        super().__init__(message)
        self.code = code


# ---------------------------------------------------------------- config, topics, servers

def config_path(env=None):
    env = os.environ if env is None else env
    base = env.get("XDG_CONFIG_HOME") or os.path.join(env.get("HOME") or os.path.expanduser("~"), ".config")
    return os.path.join(base, "ntf-ai", "config.json")


def load_config(path=None, *, strict=False):
    path = path or config_path()
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        if strict and not isinstance(data, dict):
            raise NtfError("expected a config object")
        return data if isinstance(data, dict) else {}
    except FileNotFoundError:
        return {}
    except (OSError, ValueError) as e:
        raise NtfError(f"can't read {path}: {e}. Fix or delete it, then run `ntf topic new --save`.")


def save_config(updates, path=None):
    path = path or config_path()
    data = load_config(path)
    data.update({k: v for k, v in updates.items() if v is not None})
    return write_config(data, path)


def write_config(data, path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)
    return path


def check_topic(topic, answers=True):
    if not topic:
        raise NtfError("no topic. Run `ntf connect` (notif 1.48 or later) or `ntf topic new --save` once, or pass --topic.", EXIT_USAGE)
    if not TOPIC_RE.match(topic) or topic in RESERVED_TOPICS:
        raise NtfError(f"invalid topic {topic!r}: use 1-64 letters, digits, '-' or '_' (not a reserved name like "
                       "'docs' or 'app').", EXIT_USAGE)
    if answers and len(topic) + len(ANSWERS_SUFFIX) > 64:
        raise NtfError(f"topic {topic!r} is too long for its {ANSWERS_SUFFIX} topic: keep it to 56 characters.",
                       EXIT_USAGE)
    return topic


def new_topic():
    return "agent-" + secrets.token_hex(16)


def normalize_server(server):
    server = (server or DEFAULT_SERVER).strip().rstrip("/")
    if "://" not in server:
        server = "https://" + server
    parts = urllib.parse.urlsplit(server)
    if parts.scheme not in ("http", "https") or not parts.netloc or parts.query or parts.fragment:
        raise NtfError(f"invalid server {server!r}: use a URL like https://ntf-ai.app or https://ntfy.example.com",
                       EXIT_USAGE)
    return server


class PasswordSourceError(NtfError):
    """An explicitly selected topic password source could not be used."""


def resolve(args, env=None, cfg=None):
    """Settings from flags, then the environment, then the config file."""
    env = os.environ if env is None else env
    cfg = load_config(config_path(env)) if cfg is None else cfg
    pick = lambda flag, *names, key=None: next(
        (v for v in [getattr(args, flag, None)] + [env.get(n) for n in names] + [cfg.get(key or flag)] if v), None)
    password_file = getattr(args, "password_file", None)
    password_env = getattr(args, "password_env", None)
    if password_file:
        try:
            with open(os.path.expanduser(password_file), encoding="utf-8") as f:
                password = f.read().rstrip("\r\n")
        except (OSError, UnicodeError):
            raise PasswordSourceError("can't read --password-file as UTF-8", EXIT_USAGE)
    else:
        password = env.get(password_env or "NTF_TOPIC_PASSWORD")
    if (password_file or password_env) and not password:
        raise PasswordSourceError("topic password is empty or missing; set the named environment variable or password file", EXIT_USAGE)
    return {
        "topic_password": password,
        "topics": cfg.get("topics", {}),
        "e2e_strict": getattr(args, "e2e_strict", False),
        "server": normalize_server(pick("server", "NTF_SERVER", "NTF_AI_SERVER")),
        "topic": pick("topic", "NTF_TOPIC", "NTF_AI_TOPIC"),
        "token": pick("token", "NTF_TOKEN", "NTF_AI_TOKEN"),
        "user": pick("user", "NTF_USER", "NTF_AI_USER"),
        "agent_name": pick("agent_name", "NTF_AGENT"),
        "avatar": pick("avatar", "NTF_AVATAR"),
        "ledger_path": os.path.join(os.path.dirname(config_path(env)), "asks.jsonl"),
        "download_dir": inbox_path(env),
        "mcp_invites": env.get("NTF_MCP_INVITES") == "1",
    }


def inbox_path(env=None):
    """Where the MCP server saves what the person sent, unless a call names a folder: ~/.cache/ntf-ai/inbox."""
    env = os.environ if env is None else env
    base = env.get("XDG_CACHE_HOME") or os.path.join(env.get("HOME") or os.path.expanduser("~"), ".cache")
    return os.path.join(base, "ntf-ai", "inbox")


def mcp_download_folder(inbox, requested=None):
    """The folder an MCP call may save into: the inbox, or a folder inside it (ntf 0.5.1). The calling model picks
    `requested`, so it is confined: a relative name is a subfolder of the inbox, and any path whose real location
    (symlinks resolved) is outside the inbox is refused. The CLI's --download flag is typed by a person and is not
    confined."""
    root = os.path.realpath(os.path.expanduser(inbox))
    if requested is None or requested == "":
        return root
    if not isinstance(requested, str) or "\0" in requested:
        raise NtfError("download_dir must be a folder name or path inside " + root, EXIT_USAGE)
    want = os.path.realpath(os.path.join(root, os.path.expanduser(requested)))
    if os.path.commonpath([root, want]) != root:
        raise NtfError(f"download_dir must be inside the inbox {root}; {requested!r} is outside it", EXIT_USAGE)
    return want


def topic_url(server, topic):
    return f"{server}/{topic}"


def parse_priority(value):
    if value is None:
        return None
    v = str(value).strip().lower()
    if v in PRIORITIES:
        return PRIORITIES[v]
    if v.isdigit() and 1 <= int(v) <= 5:
        return int(v)
    raise NtfError(f"invalid priority {value!r}: use 1-5 or min, low, default, high, max.", EXIT_USAGE)


def parse_tags(values):
    tags = []
    for v in values or []:
        tags += [t.strip() for t in str(v).split(",") if t.strip()]
    return tags


def parse_since(value, now=None):
    """'all', 'latest', a message id, a unix time, or a duration such as 30s, 10m, 2h, 1d."""
    if value is None:
        return "all"
    v = str(value).strip()
    if v in ("all", "latest", "none"):
        return v
    m = re.fullmatch(r"(\d+)([smhd])", v)
    if m:
        return v
    if v.isdigit():
        return v
    if re.fullmatch(r"[A-Za-z0-9]{12}", v):
        return v
    raise NtfError(f"invalid --since {value!r}: use all, latest, a duration (10m, 2h), a unix time or a message id.",
                   EXIT_USAGE)


# ---------------------------------------------------------------- HTTP

def encode_header(value):
    """ntfy decodes RFC 2047 encoded words, so non-ASCII header values survive."""
    value = str(value).replace("\r", " ").replace("\n", " ") if value is not None else ""
    try:
        value.encode("ascii")
        return value
    except UnicodeEncodeError:
        return "=?UTF-8?B?" + base64.b64encode(value.encode("utf-8")).decode("ascii") + "?="


def _origin(url):
    parts = urllib.parse.urlsplit(url)
    scheme = (parts.scheme or "").lower()
    try:
        port = parts.port
    except ValueError:
        port = None
    return scheme, (parts.hostname or "").lower(), port or {"http": 80, "https": 443}.get(scheme)


# ntfy v2.31.1 serves attachments at /file/<id>[.<ext>] (server.go fileRegex); other GET paths can publish.
FILE_PATH = re.compile(r"/file/[-_A-Za-z0-9]{1,64}(?:\.[A-Za-z0-9]{1,16})?")
_NAT64 = ipaddress.ip_network("64:ff9b::/96")
_NAT64_LOCAL = ipaddress.ip_network("64:ff9b:1::/48")
_V4_COMPAT = ipaddress.ip_network("::/96")


def _embedded_ipv4(ip):
    """IPv4 addresses carried inside an IPv6 address: mapped, NAT64, IPv4-compatible, 6to4 and Teredo."""
    if ip.version != 6:
        return []
    out = []
    if ip.ipv4_mapped:
        out.append(ip.ipv4_mapped)
    if ip in _NAT64 or ip in _V4_COMPAT:
        out.append(ipaddress.IPv4Address(int(ip) & 0xFFFFFFFF))
    if ip.sixtofour:
        out.append(ip.sixtofour)
    if ip.teredo:
        out.extend(ip.teredo)
    return out


def _address_blocked(ip):
    if ip.version == 6 and ip in _NAT64_LOCAL:
        return True  # local-use NAT64 (RFC 8215): the embedded address isn't at a fixed place, and it's never public
    if any(_address_blocked(v4) for v4 in _embedded_ipv4(ip)):
        return True
    return not ip.is_global or ip.is_multicast


def _public_ip(host, port):
    """Resolve `host` and return one address to connect to, refusing it if any address is not public.

    Every address is checked because a name can resolve to a public and a private address at once; the caller connects
    to the returned address so a second lookup can't swap in another one.
    """
    try:
        infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except socket.gaierror as e:
        raise NtfError(f"can't resolve {host}: {e.strerror}")
    addrs = []
    for info in infos:
        ip = ipaddress.ip_address(info[4][0].split("%")[0])
        if _address_blocked(ip):
            raise NtfError(f"not downloading from {host}: it resolves to {ip}, a loopback, private, link-local or "
                           "other non-public address")
        addrs.append(str(ip))
    if not addrs:
        raise NtfError(f"can't resolve {host}")
    return addrs[0]


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None  # redirects are followed by Client._request, which decides whether credentials go along


_OPENER = urllib.request.build_opener(_NoRedirect)


class Client:
    def __init__(self, server, token=None, user=None, timeout=30, protect=()):
        self.server = normalize_server(server)
        self.origin = _origin(self.server)
        self.timeout = timeout
        self.auth = None
        self.topic_password = None
        self.e2e_strict = False
        self.undecryptable = 0
        self._undecryptable_ids = set()
        self.replayed = 0
        self._ciphertexts = {}  # sha256 of an encrypted body -> the (topic, id) that first carried it
        self._topic_keys = {}
        self._hidden = {}  # value -> placeholder, for error messages
        if token:
            self.auth = "Bearer " + token
            self._hidden[token] = "<token>"
        elif user:
            if ":" not in user:
                raise NtfError("--user must be name:password", EXIT_USAGE)
            self.auth = "Basic " + base64.b64encode(user.encode("utf-8")).decode("ascii")
            name, _, password = user.partition(":")
            self._hidden[user] = "<user>"
            if password:
                self._hidden[password] = "<password>"
        if self.auth:
            self._hidden[self.auth.split(" ", 1)[1]] = "<credentials>"
        for topic in protect:
            self.protect(topic)
        scheme, host, port = self.origin
        self.server_origins = {self.origin}
        if scheme == "https" and host in SAME_SERVER_HOSTS:
            self.server_origins |= {("https", h, 443) for h in SAME_SERVER_HOSTS}

    def protect(self, topic):
        """Keep this topic (the password to the channel) out of error messages."""
        if topic:
            self._hidden[topic] = "<topic>"

    def _safe(self, text):
        text = str(text)
        text = re.sub(r"(https?://)[^/@\s]+@", r"\1", text)  # user:pass@ in a URL
        for value in sorted(self._hidden, key=len, reverse=True):
            for form in {value, urllib.parse.quote(value, safe=""), urllib.parse.quote_plus(value)}:
                text = text.replace(form, self._hidden[value])
        return text

    def _request(self, method, url, data=None, headers=None, timeout=None):
        for _ in range(MAX_REDIRECTS + 1):
            h = {"User-Agent": f"ntf-ai/{VERSION}"}
            if self.auth and _origin(url) == self.origin:  # credentials never leave the configured server
                h["Authorization"] = self.auth
            h.update(headers or {})
            req = urllib.request.Request(url, data=data, method=method, headers=h)
            try:
                return _OPENER.open(req, timeout=timeout or self.timeout)
            except urllib.error.HTTPError as e:
                location = e.headers.get("Location") if e.headers else None
                if e.code in (301, 302, 303, 307, 308) and location and method in ("GET", "HEAD"):
                    url = urllib.parse.urljoin(url, location)
                    if urllib.parse.urlsplit(url).scheme not in ("http", "https"):
                        break
                    continue
                detail = ""
                try:
                    body = e.read().decode("utf-8", "replace")
                    detail = json.loads(body).get("error", "") or body.strip()
                except Exception:
                    pass
                hint = {401: " (this server needs --token or --user)", 403: " (no access to this topic)",
                        429: " (rate limited; wait and retry)", 413: " (too large for this server)"}.get(e.code, "")
                if e.code in (301, 302, 303, 307, 308):
                    hint = " (the server redirected; use the address it redirects to as --server)"
                err = NtfError(self._safe(f"{method} {url} failed: HTTP {e.code} {detail}{hint}".rstrip()))
                err.status = e.code
                err.retry_after = e.headers.get("Retry-After") if e.headers else None
                raise err
            except (urllib.error.URLError, socket.timeout, OSError) as e:
                reason = getattr(e, "reason", e)
                err = NtfError(self._safe(f"{method} {url} failed: {reason}"))
                err.status = None
                err.retry_after = None
                raise err
        err = NtfError(self._safe(f"{method} {url} failed: too many redirects"))
        err.status = None
        err.retry_after = None
        raise err

    def publish(self, topic, message="", title=None, priority=None, tags=None, click=None, attach_url=None,
                markdown=False, actions=None, filename=None, sequence_id=None, icon=None):
        body = {"topic": topic, "message": message}
        for k, v in (("title", title), ("priority", priority), ("tags", tags), ("click", click),
                     ("attach", attach_url), ("actions", actions), ("filename", filename),
                     ("sequence_id", sequence_id), ("icon", icon)):
            if v:
                body[k] = v
        if markdown:
            body["markdown"] = True
        encoded = self.encode_publish(body)
        headers = {"Content-Type": "application/json"}
        if self.topic_password:
            headers["X-Encoding"] = "jwe"
        with self._request("POST", self.server + "/", json.dumps(encoded).encode("utf-8"), headers) as r:
            return json.loads(r.read().decode("utf-8"))

    def _topic_key(self, topic):
        cache_key = (topic, self.topic_password)
        if cache_key not in self._topic_keys:
            self._topic_keys[cache_key] = derive_topic_key(self.topic_password, self.server, topic)
        return self._topic_keys[cache_key]

    def encode_publish(self, body):
        if not self.topic_password:
            return body
        if body.get("attach") or body.get("filename"):
            raise NtfError("encrypted attachments are not supported; send text without --attach or --attach-url", EXIT_USAGE)
        payload = {k: body[k] for k in ENCRYPTED_FIELDS if k in body}
        plaintext = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        outer = dict(topic=body["topic"], message=encrypt_jwe(self._topic_key(body["topic"]), plaintext))
        if body.get("sequence_id"):
            outer["sequence_id"] = body["sequence_id"]
        body_tags = body.get("tags", [])
        tags = [t for t in body_tags
                if t == ACK_TAG or t == "ans" or t.startswith("re-") or t == AGENT_TAG and ACK_TAG in body_tags]
        if tags:
            outer["tags"] = tags
        return outer

    def decode_answer(self, message):
        """Only authenticated inner metadata can identify an encrypted answer or acknowledgment."""
        text = message.get("message", "")
        if message.get("event") != "message" or not isinstance(text, str) or not looks_encrypted(text):
            return message, False  # includes plaintext replies from old HTTP buttons
        try:
            if not self.topic_password:
                raise NtfError("topic password needed")
            plaintext = decrypt_jwe(self._topic_key(message["topic"]), text).decode("utf-8")
            try:
                payload = json.loads(plaintext)
            except ValueError:
                payload = None
            if not isinstance(payload, dict):
                payload = {"message": plaintext}  # upstream also permits authenticated raw text
            digest = jwe_digest(text)
            first = self._ciphertexts.setdefault(digest, (message.get("topic"), message.get("id")))
            if first != (message.get("topic"), message.get("id")):
                # The same ciphertext posted again (a replay): the first copy wins, the copy is skipped.
                self.replayed += 1
                if self.replayed == 1:
                    sys.stderr.write("ntf: skipped a repeated encrypted message (a replay of an earlier one)\n")
                return None, False
            # Outer fields outside ENCRYPTED_FIELDS are not authenticated; an attachment there could be anyone's.
            decoded = {k: v for k, v in message.items() if k not in ENCRYPTED_FIELDS and k not in UNAUTHENTICATED_OUTER}
            decoded.update({k: v for k, v in payload.items() if k in ENCRYPTED_FIELDS})
            if not isinstance(decoded.get("message", ""), str):
                raise NtfError("invalid encrypted message text")
            if isinstance(decoded.get("tags"), str):
                decoded["tags"] = parse_tags([decoded["tags"]])
            if not isinstance(decoded.get("tags", []), list) or not all(isinstance(t, str) for t in decoded.get("tags", [])):
                raise NtfError("invalid encrypted tags")
            if isinstance(decoded.get("priority"), str):
                decoded["priority"] = parse_priority(decoded["priority"])
            return decoded, True
        except (NtfError, UnicodeError, KeyError, TypeError):
            identity = (message.get("topic"), message.get("id"))
            if not identity[1] or identity not in self._undecryptable_ids:
                self.undecryptable += 1
                self._undecryptable_ids.add(identity)
                if self.undecryptable == 1:
                    sys.stderr.write("ntf: skipped an undecryptable message; check the topic password and server spelling\n")
            return None, False

    def capabilities(self):
        self.capabilities_status = None
        try:
            with self._request("GET", self.server + "/v1/ntfyme/capabilities") as r:
                data = json.loads(r.read())
                return data if isinstance(data, dict) else {}
        except (NtfError, ValueError) as exc:
            self.capabilities_status = getattr(exc, "status", None)
            return {}  # stock servers do not advertise protocol retention

    def upload(self, topic, path, message="", title=None, priority=None, tags=None, click=None, markdown=False,
               actions=None, filename=None, sequence_id=None, icon=None):
        """Publish a local file as the attachment with ntfy's PUT; the message travels in headers."""
        if self.topic_password:
            raise NtfError("encrypted attachments are not supported; send text without --attach", EXIT_USAGE)
        try:
            with open(path, "rb") as f:
                data = f.read()
        except OSError as e:
            raise NtfError(f"can't read {path}: {e.strerror}", EXIT_USAGE)
        h = {"Filename": encode_header(filename or os.path.basename(path)),
             "Content-Type": "application/octet-stream"}
        if message:
            h["Message"] = encode_header(message)
        if title:
            h["Title"] = encode_header(title)
        if priority:
            h["Priority"] = str(priority)
        if tags:
            h["Tags"] = encode_header(",".join(tags))
        if icon:
            h["Icon"] = icon
        if click:
            h["Click"] = click
        if markdown:
            h["Markdown"] = "yes"
        if actions:
            h["Actions"] = encode_header(json.dumps(actions, ensure_ascii=False))
        if sequence_id:
            h["X-Sequence-ID"] = sequence_id
        with self._request("PUT", topic_url(self.server, topic), data, h, timeout=max(self.timeout, 120)) as r:
            return json.loads(r.read().decode("utf-8"))

    def poll(self, topics, since="all"):
        url = f"{self.server}/{','.join(topics)}/json?" + urllib.parse.urlencode({"poll": "1", "since": since})
        with self._request("GET", url) as r:
            return [m for m in (parse_line(l) for l in r) if m]

    def stream(self, topics, since, deadline, clock=time.monotonic, idle=60.0):
        """Yield events from a JSON stream until `deadline` (a `clock()` value) or the server closes it.

        Each read waits at most until the deadline, so a caller's timeout holds even while keepalives arrive.
        """
        url = f"{self.server}/{','.join(topics)}/json" + ("?" + urllib.parse.urlencode({"since": since})
                                                            if since else "")
        remaining = deadline - clock()
        if remaining <= 0:
            return
        r = self._request("GET", url, timeout=max(0.5, min(remaining, idle)))
        sock = getattr(getattr(getattr(r, "fp", None), "raw", None), "_sock", None)
        with r:
            while True:
                remaining = deadline - clock()
                if remaining <= 0:
                    return
                if sock is not None:
                    sock.settimeout(max(0.2, min(remaining, idle)))
                try:
                    line = r.readline()
                except (socket.timeout, TimeoutError):
                    if deadline - clock() <= 0.05:
                        return
                    raise
                if not line:
                    return
                m = parse_line(line)
                if m:
                    yield m

    def download(self, url, folder, name, allow_external=False, max_bytes=DEFAULT_MAX_DOWNLOAD_MB * 1024 * 1024):
        """Save an attachment into `folder` and return its path.

        The URL comes from a message, and anyone who knows the topic can post one, so: only the configured server
        unless `allow_external`; other hosts only at public addresses; credentials only to the configured server, on
        every redirect hop too; at most `max_bytes`; and a file name that stays inside `folder`.
        """
        for _ in range(MAX_REDIRECTS + 1):
            scheme, host, port = _origin(url)
            if scheme not in ("http", "https") or not host:
                raise NtfError("not downloading an attachment that isn't an http(s) URL")
            ip = None
            parts = urllib.parse.urlsplit(url)
            # Only the attachment route counts as the server's own: other GET paths (/<topic>/publish?message=,
            # /send, /trigger) publish, and a hostile message must not make us call them with the user's login.
            own = (scheme, host, port) in self.server_origins and not parts.query and self._file_path(parts.path)
            if not own:
                if not allow_external:
                    raise NtfError(f"not downloading from {host}: not an attachment link on your server "
                                   f"({self.origin[1]}); pass --allow-external-downloads to fetch other links")
                ip = self._public_ip(host, port)
            conn = _connection(scheme, host, port, ip, max(self.timeout, 120))
            h = {"User-Agent": f"ntf-ai/{VERSION}"}
            if self.auth and own and (scheme, host, port) == self.origin:
                h["Authorization"] = self.auth
            try:
                conn.request("GET", (parts.path or "/") + ("?" + parts.query if parts.query else ""), headers=h)
                r = conn.getresponse()
                if r.status in (301, 302, 303, 307, 308) and r.getheader("Location"):
                    url = urllib.parse.urljoin(url, r.getheader("Location"))
                    continue
                if r.status != 200:
                    raise NtfError(f"download from {host} failed: HTTP {r.status}")
                length = r.getheader("Content-Length")
                if length and length.isdigit() and int(length) > max_bytes:
                    raise NtfError(f"not downloading from {host}: {int(length)} bytes is over the "
                                   f"{max_bytes} byte limit (--max-download-mb)")
                return _save(r, folder, name, max_bytes, host)
            except (OSError, http.client.HTTPException) as e:
                raise NtfError(f"download from {host} failed: {e}")
            finally:
                conn.close()
        raise NtfError("download failed: too many redirects")

    _public_ip = staticmethod(_public_ip)

    def _file_path(self, path):
        prefix = urllib.parse.urlsplit(self.server).path.rstrip("/")
        return path.startswith(prefix + "/") and FILE_PATH.fullmatch(path[len(prefix):]) is not None


def _connection(scheme, host, port, ip, timeout):
    """An HTTP(S) connection to `host`, made to the already-checked address `ip` when given."""
    if scheme == "https":
        import ssl
        conn = http.client.HTTPSConnection(host, port, timeout=timeout, context=ssl.create_default_context())
    else:
        conn = http.client.HTTPConnection(host, port, timeout=timeout)
    if ip:
        def connect(conn=conn):
            sock = socket.create_connection((ip, port), timeout)
            conn.sock = (conn._context.wrap_socket(sock, server_hostname=host) if scheme == "https" else sock)
        conn.connect = connect
    return conn


def _reserve(folder, name, mode=None):
    """Create a new file named like `name` in `folder` and return (path, open file); never overwrites."""
    if mode is not None and not os.path.exists(folder):
        os.makedirs(folder, mode=mode, exist_ok=True)
    else:
        os.makedirs(folder, exist_ok=True)
    base = safe_filename(name)
    stem, ext = os.path.splitext(base)
    for n in range(10000):
        path = os.path.join(folder, base if n == 0 else f"{stem}-{n}{ext}")
        if os.path.lexists(path):  # Windows' O_EXCL writes through a planted symlink, so look first
            continue
        try:
            f = open(path, "xb")  # never overwrite, never follow a planted symlink
            return path, f
        except FileExistsError:
            continue
    raise NtfError(f"too many files named {base} in {folder}")


def _save(r, folder, name, max_bytes, host):
    path, f = _reserve(folder, name)
    size = 0
    try:
        with f:
            while True:
                chunk = r.read(65536)
                if not chunk:
                    break
                size += len(chunk)
                if size > max_bytes:
                    raise NtfError(f"not downloading from {host}: over the {max_bytes} byte limit "
                                   "(--max-download-mb)")
                f.write(chunk)
    except BaseException:
        os.unlink(path)
        raise
    return path


def parse_line(line):
    if isinstance(line, bytes):
        line = line.decode("utf-8", "replace")
    line = line.strip()
    if not line:
        return None
    try:
        m = json.loads(line)
    except ValueError:
        return None
    return m if isinstance(m, dict) else None


def safe_filename(name):
    """A plain file name: no directory part, no separators, no leading dot, never '.' or '..'."""
    name = str(name or "").replace("\\", "/").split("/")[-1]
    name = re.sub(r"[^\w.\- ]+", "_", name).strip(" .")
    name = re.sub(r"\.{2,}", ".", name)
    return name[:120].rstrip(" .") or "attachment"


# ---------------------------------------------------------------- images and files (from ntf 0.5.0)

HEIC_BRANDS = (b"heic", b"heix", b"hevc", b"hevx", b"heim", b"heis", b"hevm", b"hevs")
HEIF_BRANDS = (b"mif1", b"msf1")


def sniff_type(path):
    """An image's type from its first bytes (png, jpeg, gif, webp, heic, heif), or None. Names and a server's
    Content-Type are what the sender says; the bytes are what an image viewer will see."""
    try:
        with open(path, "rb") as f:
            head = f.read(32)
    except OSError:
        return None
    if head.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    if head.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    if head[:6] in (b"GIF87a", b"GIF89a"):
        return "image/gif"
    if head[:4] == b"RIFF" and head[8:12] == b"WEBP":
        return "image/webp"
    if head[4:8] == b"ftyp" and head[8:12] in HEIC_BRANDS:
        return "image/heic"
    if head[4:8] == b"ftyp" and head[8:12] in HEIF_BRANDS and b"avif" not in head[16:32]:
        return "image/heic" if b"heic" in head[16:32] else "image/heif"
    return None


def attachment_type(path, att=None):
    """The saved file's type: sniffed for images, else the server's `attachment.type`, else a guess from the name."""
    att = att if isinstance(att, dict) else {}
    guessed = mimetypes.guess_type(str(att.get("name") or path or ""))[0]
    return sniff_type(path) or (att.get("type") if isinstance(att.get("type"), str) else None) or guessed \
        or "application/octet-stream"


def is_default_body(m):
    """True when a message's text is ntfy's own body for a file sent with no message ("You received a file: NAME"),
    which the person never wrote. notif 1.32's compose sheet sends a photo that way when no text is typed."""
    att = m.get("attachment")
    return isinstance(att, dict) and bool(att.get("name")) and m.get("message") == DEFAULT_FILE_BODY.format(att["name"])


def _sips_jpeg(src, name, extra=()):
    """A JPEG made from `src` by macOS `sips`, saved beside it as a new file named like `name`; None when sips is
    absent (other systems) or fails. Optional by design: callers keep the original either way."""
    try:
        if os.path.islink(src) or not os.path.isfile(src) or os.path.getsize(src) > SIPS_INPUT_MAX:
            return None
    except (OSError, TypeError):
        return None
    if not (sniff_type(src) or "").startswith("image/"):
        return None
    sips = shutil.which("sips")
    if not sips:
        return None
    path, f = _reserve(os.path.dirname(src) or ".", name)
    f.close()
    try:
        r = subprocess.run([sips, *extra, "-s", "format", "jpeg", os.path.abspath(src), "--out", os.path.abspath(path)],
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)
        ok = r.returncode == 0 and sniff_type(path) == "image/jpeg"  # sips exits 0 on a file it skipped
    except (OSError, subprocess.SubprocessError):
        ok = False
    if not ok:
        try:
            os.unlink(path)
        except OSError:
            pass
        return None
    return path


def jpeg_copy(path):
    """For a downloaded HEIC/HEIF photo (iPhone camera format), a JPEG copy beside it, so an agent that can't read
    HEIC can look at it. macOS only (`sips`); None elsewhere, or for any other file."""
    if not path or sniff_type(path) not in ("image/heic", "image/heif"):
        return None
    return _sips_jpeg(path, os.path.splitext(os.path.basename(path))[0] + ".jpg")


def image_preview(path):
    """A smaller JPEG (longest side PREVIEW_LONG_SIDE) for an image too large to hand an agent inline; macOS only."""
    return _sips_jpeg(path, os.path.splitext(os.path.basename(path))[0] + "-preview.jpg",
                      ("-Z", str(PREVIEW_LONG_SIDE), "-s", "formatOptions", "80"))


def banner_note(path, filename=None):
    """A warning for an image the notification banner won't show (over 5 MB, or not PNG/JPEG/GIF); None otherwise.
    The file still sends: the app shows it in the message list and on the message page."""
    try:
        size = os.path.getsize(path)
    except (OSError, TypeError):
        return None
    kind = sniff_type(path)
    if not kind:
        return None
    name = os.path.basename(filename or path)
    if size > BANNER_IMAGE_MAX:
        return (f"{name} is {size / 1048576:.1f} MB: notif shows it in the app (files up to 15 MB on ntf-ai.app) "
                "but not as a picture in the notification banner, which shows images up to 5 MB. Send a smaller "
                "PNG or JPEG to see it in the banner.")
    if kind in ("image/heic", "image/heif", "image/webp"):
        return (f"{name} is {kind[6:].upper()}: notif shows it in the app, but the notification banner shows only "
                "PNG, JPEG and GIF. Send PNG or JPEG to see it in the banner.")
    return None


def saved_info(path, att=None):
    """What an agent needs about a downloaded attachment: its path, type and, for HEIC/HEIF, a JPEG copy."""
    info = {"downloaded": path, "attachment_type": attachment_type(path, att)}
    jpeg = jpeg_copy(path)
    if jpeg:
        info["downloaded_jpeg"] = jpeg
    return info


def image_block(path, kind):
    """An MCP image content block for a file the model can look at, and the path it came from (the file itself or
    a smaller JPEG preview); (None, None) when it can't be shown inline."""
    if kind not in INLINE_IMAGE_TYPES:
        return None, None
    try:
        size = os.path.getsize(path)
    except OSError:
        return None, None
    shown = path
    if size > INLINE_IMAGE_MAX:
        shown = image_preview(path)
        if not shown or os.path.getsize(shown) > INLINE_IMAGE_MAX:
            return None, None
        kind = "image/jpeg"
    with open(shown, "rb") as f:
        data = base64.b64encode(f.read()).decode("ascii")
    return {"type": "image", "data": data, "mimeType": kind}, shown


# ---------------------------------------------------------------- AES-256-GCM and the app's compact JWE format (stdlib only)

_AES_SBOX = bytes.fromhex(
    '637c777bf26b6fc53001672bfed7ab76ca82c97dfa5947f0add4a2af9ca472c0'
    'b7fd9326363ff7cc34a5e5f171d8311504c723c31896059a071280e2eb27b275'
    '09832c1a1b6e5aa0523bd6b329e32f8453d100ed20fcb15b6acbbe394a4c58cf'
    'd0efaafb434d338545f9027f503c9fa851a3408f929d38f5bcb6da2110fff3d2'
    'cd0c13ec5f974417c4a77e3d645d197360814fdc222a908846eeb814de5e0bdb'
    'e0323a0a4906245cc2d3ac629195e479e7c8376d8dd54ea96c56f4ea657aae08'
    'ba78252e1ca6b4c6e8dd741f4bbd8b8a703eb5664803f60e613557b986c11d9e'
    'e1f8981169d98e949b1e87e9ce5528df8ca1890dbfe6426841992d0fb054bb16')


def _aes_xtime(value):
    return ((value << 1) ^ (0x11b if value & 0x80 else 0)) & 255


def _aes_keys(key):
    if len(key) != 32:
        raise NtfError('AES-256 requires a 32-byte key')
    # AES-256: eight input words expand to fifteen 16-byte round keys.
    words = [list(key[i:i+4]) for i in range(0,32,4)]
    rcon = 1
    for i in range(8,60):
        w = words[-1][:]
        if i % 8 == 0:
            w = [_AES_SBOX[x] for x in w[1:] + w[:1]]
            w[0] ^= rcon
            rcon = _aes_xtime(rcon)
        elif i % 8 == 4:
            w = [_AES_SBOX[x] for x in w]
        words.append([a ^ b for a,b in zip(words[i-8],w)])
    return [sum(words[i:i+4],[]) for i in range(0,60,4)]


def _aes_block(block, keys):
    # Column-major AES state; SubBytes and ShiftRows share one pass.
    state = [a ^ b for a,b in zip(block, keys[0])]
    for round_number in range(1,15):
        shifted = [_AES_SBOX[state[r + 4*((c+r)%4)]] for c in range(4) for r in range(4)]
        state = shifted[:]
        if round_number != 14:
            for c in range(0,16,4):
                a,b,d,e = shifted[c:c+4]
                total = a ^ b ^ d ^ e
                state[c:c+4] = [a ^ total ^ _aes_xtime(a ^ b), b ^ total ^ _aes_xtime(b ^ d),
                                d ^ total ^ _aes_xtime(d ^ e), e ^ total ^ _aes_xtime(e ^ a)]
        state = [a ^ b for a,b in zip(state, keys[round_number])]
    return bytes(state)


def _gcm_multiply(x, y):
    product = 0
    for bit in range(127,-1,-1):
        if (x >> bit) & 1:
            product ^= y
        y = (y >> 1) ^ (0xe1000000000000000000000000000000 if y & 1 else 0)
    return product


def _gcm_tag(keys, iv, ciphertext, aad):
    # GHASH folds padded AAD and ciphertext, then their lengths in bits.
    h = int.from_bytes(_aes_block(bytes(16),keys),'big')
    state = 0
    for data in (aad,ciphertext):
        for i in range(0,len(data),16):
            state = _gcm_multiply(state ^ int.from_bytes(data[i:i+16].ljust(16,b'\0'),'big'),h)
    lengths = (len(aad)*8).to_bytes(8,'big') + (len(ciphertext)*8).to_bytes(8,'big')
    state = _gcm_multiply(state ^ int.from_bytes(lengths,'big'),h)
    mask = int.from_bytes(_aes_block(iv+b'\0\0\0\1',keys),'big')
    return (state ^ mask).to_bytes(16,'big')


def _gcm_crypt(keys, iv, data):
    out = bytearray()
    for i in range(0,len(data),16):
        counter = (i//16 + 2).to_bytes(4,'big')
        stream = _aes_block(iv+counter,keys)
        out.extend(a ^ b for a,b in zip(data[i:i+16],stream))
    return bytes(out)


def aes_gcm_encrypt(key, iv, plaintext, aad=b''):
    if len(iv) != 12:
        raise NtfError('AES-GCM requires a 12-byte IV')
    keys = _aes_keys(key)
    ciphertext = _gcm_crypt(keys,iv,plaintext)
    return ciphertext, _gcm_tag(keys,iv,ciphertext,aad)


def aes_gcm_decrypt(key, iv, ciphertext, tag, aad=b''):
    if len(iv) != 12 or len(tag) != 16:
        raise NtfError('invalid AES-GCM IV or tag length')
    keys = _aes_keys(key)
    expected = _gcm_tag(keys,iv,ciphertext,aad)
    if not hmac.compare_digest(expected,tag):
        raise NtfError('encrypted message authentication failed')
    return _gcm_crypt(keys,iv,ciphertext)


def b64url(data):
    return base64.urlsafe_b64encode(data).decode('ascii').rstrip('=')


def unb64url(text):
    if not re.fullmatch(r'[A-Za-z0-9_-]*',text) or len(text)%4 == 1:
        raise NtfError('invalid encrypted message encoding')
    try:
        data = base64.b64decode(text+'='*(-len(text)%4),altchars=b'-_',validate=True)
    except (ValueError,binascii.Error):
        raise NtfError('invalid encrypted message encoding')
    if b64url(data) != text:  # one spelling per value: no stray trailing bits, so a copy cannot pass as new
        raise NtfError('invalid encrypted message encoding')
    return data


def jwe_digest(text):
    """Identity of an encrypted body: its IV, tag and ciphertext bytes (the header is GCM associated data)."""
    _header, _ek, iv, ct, tag = text.strip().split('.')
    return hashlib.sha256(unb64url(iv) + unb64url(tag) + unb64url(ct)).hexdigest()


def derive_topic_key(password, server, topic):
    server = normalize_server(server)
    parts = urllib.parse.urlsplit(server)
    # Mirror Helpers.swift exactly. Custom-server spelling is part of the app's stored salt;
    # the public alias is rewritten only for a bare origin on its standard port.
    if (parts.hostname in ("ntf-ai.app", "notif.page") and not parts.path and not parts.query and not parts.fragment
            and parts.username is None and parts.password is None
            and parts.port in (None, 443 if parts.scheme == "https" else 80)):
        server = 'https://ntfy-me.com'
    salt = hashlib.sha256(topic_url(server,topic).encode('utf-8')).digest()
    return hashlib.pbkdf2_hmac('sha256',password.encode('utf-8'),salt,50000,32)


ANSWER_KEY_SEP = "~"


def answer_key(topic_key, request_id, answer):
    """From ntf 0.7.1, the body suffix an encrypted question's button POSTs: the answer plus a MAC of it and the
    request id under the topic key. The buttons are plaintext http actions (they work from the Lock Screen), but the
    key exists only inside the question's ciphertext, so a body built from the topic name alone never matches. Derived
    rather than random so reminders, `ntf status` and another process agree on it without storing it."""
    return f"{answer}{ANSWER_KEY_SEP}{_answer_mac(topic_key, request_id, answer)}"


def _answer_mac(topic_key, request_id, answer):
    return hmac.new(topic_key, b"ntf-answer-key\x00" + str(request_id).encode("utf-8", "surrogatepass") + b"\x00" +
                    str(answer).encode("utf-8", "surrogatepass"), hashlib.sha256).hexdigest()[:32]


def unkey_answer(topic_key, request_id, keyed):
    """The answer a keyed button body carries, or None when its key is not this question's. The body is whatever
    anyone posted, so this compares bytes: hmac.compare_digest raises TypeError on str with non-ASCII characters."""
    if not topic_key or not isinstance(keyed, str):
        return None
    answer, sep, mac = keyed.rpartition(ANSWER_KEY_SEP)
    if not sep:
        return None
    return answer if hmac.compare_digest(_answer_mac(topic_key, request_id, answer).encode("ascii"),
                                         mac.encode("utf-8", "surrogatepass")) else None


def answer_mac_key(client, topic):
    """The key button answers are checked with on an encrypted topic; None on a plain one."""
    password = getattr(client, "topic_password", None)
    if not password:
        return None
    own = getattr(client, "_topic_key", None)
    return own(topic) if own else derive_topic_key(password, client.server, topic)


ENCRYPTED_FIELDS = ("message", "title", "tags", "priority", "click", "icon", "markdown", "actions")
UNAUTHENTICATED_OUTER = ("attachment",)  # dropped from decrypted messages (encrypted topics carry no attachments)
_JWE_HEADER = b64url(b'{"alg":"dir","enc":"A256GCM"}')


def looks_encrypted(text):
    # JWE has five segments and an empty encrypted key; malformed candidates are skipped, never answers.
    parts = text.strip().split(".")
    return len(parts) == 5 and (not parts[1] or parts[0] == _JWE_HEADER)


def encrypt_jwe(key, plaintext, iv=None):
    # Preflight before AES work: stock ntfy treats exactly 4096 bytes as an attachment.
    encoded_size = len(_JWE_HEADER) + 4 + 16 + 22 + (4*len(plaintext)+2)//3
    if encoded_size >= 4096:
        raise NtfError('encrypted message is too large (must be under 4096 bytes); shorten it',EXIT_USAGE)
    iv = secrets.token_bytes(12) if iv is None else iv
    ciphertext,tag = aes_gcm_encrypt(key,iv,plaintext,_JWE_HEADER.encode('ascii'))
    return '.'.join((_JWE_HEADER,'',b64url(iv),b64url(ciphertext),b64url(tag)))


def decrypt_jwe(key, text):
    try:
        if len(text.encode('utf-8')) >= 4096:
            raise ValueError()
        header,ek,iv,ct,tag = text.strip().split('.')
        if ek or json.loads(unb64url(header)) != {'alg':'dir','enc':'A256GCM'}:
            raise ValueError()
        return aes_gcm_decrypt(key,unb64url(iv),unb64url(ct),unb64url(tag),header.encode('ascii'))
    except (ValueError,UnicodeError,TypeError):
        raise NtfError('invalid encrypted message')


def saved_topic_password(settings, topic):
    """The password `ntf connect` saved for this topic (from ntf 0.10.0); it never applies to another topic."""
    configured = (settings.get('topics') or {}).get(topic)
    password = configured.get('password') if isinstance(configured, dict) else None
    return password if isinstance(password, str) and password else None


def configure_encryption(client, settings, topic, required=False):
    password = settings.get('topic_password') or saved_topic_password(settings, topic)
    configured = (settings.get('topics') or {}).get(topic) or {}
    strict = settings.get('e2e_strict',False)
    if (required or configured.get('e2e') or strict) and not password:
        raise NtfError('this topic or question is encrypted; set NTF_TOPIC_PASSWORD, --password-env VAR or --password-file PATH',EXIT_USAGE)
    client.topic_password = password
    client.e2e_strict = bool(strict or configured.get('e2e'))  # a topic configured E2E is strict too
    if password:
        client._hidden[password] = '<topic password>'
    return client



# ---------------------------------------------------------------- agent protocol v2

SCHEMA_URL = "https://ntf-ai.app/docs/agents"
SCHEMA_LIMIT = 1536
EXIT_WITHDRAWN = 5
EXIT_INVALID = 6
EXIT_UNAUTHENTICATED = 7
EXIT_DISMISSED = 8
_CONTROL_RE = re.compile(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]")


def safe_text(value):
    """Text from the topic as a terminal may show it: C0 controls (but newline and tab), DEL and C1 controls become a
    visible \\xNN, so a message cannot move the cursor, retitle the window or hide text. JSON output is never escaped."""
    return _CONTROL_RE.sub(lambda m: "\\x%02x" % ord(m.group()), str(value))


def unauthenticated_answer(client, res):
    """An answer on an encrypted topic that does not prove the topic password and this question (non-strict mode)."""
    return bool(getattr(client, "topic_password", None)) and res.get("status") == "answered" \
        and "answer" in res and not res.get("authenticated")
KEY_RE = re.compile(r"[A-Za-z0-9_.-]{1,40}\Z")


def compact_json(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def _number(value):
    try:
        return type(value) in (int, float) and math.isfinite(value)
    except OverflowError:
        return False


def _date_value(value, mode):
    if not isinstance(value, str):
        raise ValueError("date must be a string")
    if mode == "date" and re.fullmatch(r"\d{4}-\d{2}-\d{2}", value):
        return datetime.date.fromisoformat(value)
    if mode == "time" and re.fullmatch(r"\d{2}:\d{2}", value):
        return datetime.time.fromisoformat(value)
    if mode == "datetime" and re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})", value):
        # Python 3.9 accepts only three or six fractional digits; normalize to microseconds.
        value = re.sub(r"\.(\d+)", lambda m: "." + (m.group(1) + "000000")[:6], value)
        return datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
    raise ValueError("date format does not match mode")


def validate_schema(schema, now=None, publishing=False, field=False):
    """Validate known v2 fields; unknown additive keys survive the compact encoding."""
    def need(ok, message):
        if not ok:
            raise NtfError("invalid question schema: " + message, EXIT_USAGE)
    need(isinstance(schema, dict), "expected an object")
    kind = schema.get("kind")
    need(field or type(schema.get("v")) is int and schema["v"] == 2, "v must be 2")
    kinds = ("choice", "number", "date", "text") + (() if field else ("form",))
    if kind not in kinds:
        suggestion = ""
        if kind in ("multi", "select", "options", "buttons", "bool", "boolean", "yesno"):
            labels = ("Yes", "No") if kind in ("bool", "boolean", "yesno") else ("A", "B")
            correction = dict(kind="choice", options=[dict(k=x.lower(), l=x) for x in labels])
            if kind == "multi" and not field:
                correction["multi"] = True
            if field:
                correction.update(k="answer", l="Answer")
                suggestion = "\nForm choices are single-select; use " + compact_json(correction)
            else:
                suggestion = "\nUse --spec '" + compact_json(correction) + "'"
        need(False, f"unknown kind {kind!r}; valid kinds: {', '.join(kinds)}" + suggestion)
    if field:
        need(isinstance(schema.get("k"), str) and KEY_RE.fullmatch(schema["k"]), "bad field key")
        need(isinstance(schema.get("l"), str) and 1 <= len(schema["l"]) <= 40, "field label must be 1-40 characters")
        if "opt" in schema:
            need(type(schema["opt"]) is bool, "opt must be boolean")
    if kind == "choice":
        opts = schema.get("options")
        need(isinstance(opts, list) and 2 <= len(opts) <= 12, "offer 2-12 choices")
        keys = set()
        for o in opts:
            need(isinstance(o, dict) and isinstance(o.get("k"), str) and KEY_RE.fullmatch(o["k"]), "bad option key")
            need(o["k"] not in keys, "duplicate option key")
            keys.add(o["k"])
            need(isinstance(o.get("l"), str) and 1 <= len(o["l"]) <= 40, "option label must be 1-40 characters")
            if "d" in o:
                need(type(o["d"]) is bool, "d must be boolean")
        if "multi" in schema:
            need(type(schema["multi"]) is bool, "multi must be boolean")
        need(not field or not schema.get("multi", False), "form choices must be single")
        lo, hi = schema.get("min", 1), schema.get("max", len(opts))
        need(type(lo) is int and type(hi) is int and 0 <= lo <= hi <= len(opts), "choice min/max must be counts")
        need(schema.get("multi", False) or not any(k in schema for k in ("min", "max")), "choice counts need multi")
    elif kind == "number":
        for k in ("min", "max", "step"):
            if k in schema:
                need(_number(schema[k]), k + " must be a finite number")
        need(schema.get("step", 1) > 0, "step must be positive")
        need(schema.get("min", -math.inf) <= schema.get("max", math.inf), "min exceeds max")
        if "unit" in schema:
            need(isinstance(schema["unit"], str) and len(schema["unit"]) <= 12, "unit is limited to 12 characters")
    elif kind == "date":
        mode = schema.get("mode", "datetime")
        need(mode in ("date", "time", "datetime"), "bad date mode")
        bounds = {}
        for k in ("min", "max"):
            if k in schema:
                try:
                    bounds[k] = _date_value(schema[k], mode)
                except (ValueError, TypeError):
                    need(False, k + " has the wrong date format")
        need(not ("min" in bounds and "max" in bounds) or bounds["min"] <= bounds["max"], "min exceeds max")
    elif kind == "text":
        need(type(schema.get("max", 200)) is int and 1 <= schema.get("max", 200) <= 1000, "text max must be 1-1000")
        if "placeholder" in schema:
            need(isinstance(schema["placeholder"], str) and len(schema["placeholder"]) <= 60, "placeholder is limited to 60 characters")
    elif kind == "form":
        fields = schema.get("fields")
        need(isinstance(fields, list) and 1 <= len(fields) <= 6, "a form needs 1-6 fields")
        keys = set()
        for f in fields:
            validate_schema(f, field=True)
            need(f["k"] not in keys, "duplicate field key")
            keys.add(f["k"])
    if not field:
        if "exp" in schema:
            need(type(schema["exp"]) is int, "exp must be unix seconds")
            if publishing:
                now = time.time() if now is None else now
                need(now + 60 <= schema["exp"] <= now + 7 * 86400, "exp must be 60 seconds to 7 days from now")
        if "rem" in schema:
            need(type(schema["rem"]) is int and 1 <= schema["rem"] <= 3, "rem must be 1-3")
        if "reply" in schema:
            need(type(schema["reply"]) is bool, "reply must be boolean")
        if "hint" in schema:
            need(isinstance(schema["hint"], str) and len(schema["hint"]) <= 200, "hint is limited to 200 characters")
        try:
            size = len(compact_json(schema).encode("utf-8"))
        except (ValueError, TypeError):
            need(False, "schema is not JSON")
        need(size <= SCHEMA_LIMIT, "schema exceeds 1536 bytes")
    return schema


def encode_schema(schema):
    validate_schema(schema)
    return base64.urlsafe_b64encode(compact_json(schema).encode("utf-8")).decode("ascii").rstrip("=")


def decode_schema(encoded):
    try:
        if len(encoded) > 2048 or not re.fullmatch(r"[A-Za-z0-9_-]+", encoded):
            raise ValueError()
        raw = base64.b64decode(encoded + "=" * (-len(encoded) % 4), altchars=b"-_", validate=True)
        if len(raw) > SCHEMA_LIMIT:
            raise ValueError()
        return validate_schema(json.loads(raw))
    except (ValueError, UnicodeError, binascii.Error):
        raise NtfError("invalid ask-v2 fragment", EXIT_USAGE)


def duration_seconds(value):
    if type(value) in (int, float) and math.isfinite(value) and value > 0:
        return float(value)
    m = re.fullmatch(r"(\d+(?:\.\d+)?)([smhd])", str(value))
    if not m or float(m[1]) <= 0:
        raise NtfError("use a positive duration such as 5m, 2h or 1d", EXIT_USAGE)
    return float(m[1]) * {"s": 1, "m": 60, "h": 3600, "d": 86400}[m[2]]


def parse_reminders(value):
    if not value:
        return []
    values = value.split(",") if isinstance(value, str) else value
    offsets = [duration_seconds(v) for v in values]
    if len(offsets) > 3 or any(b - a < 300 for a, b in zip([0] + offsets, offsets)):
        raise NtfError("offer at most 3 reminders, at least 5 minutes apart from the ask and each other", EXIT_USAGE)
    return offsets


def parse_choices(values):
    """Both choice spellings use the original button order: Label[=answer]."""
    return [dict(k=key, l=label) for label, key in parse_buttons(values)]


def schema_from_args(args, now=None):
    now = int(time.time() if now is None else now)
    spec = getattr(args, "spec", None)
    buttons = getattr(args, "button", None)
    advanced = getattr(args, "expires", None) or getattr(args, "remind", None)
    if spec is not None:
        if buttons or getattr(args, "multi", False):
            raise NtfError("use --spec alone for choices, or --button/--choice with --multi", EXIT_USAGE)
        try:
            if spec.startswith("@"):
                with open(spec[1:], encoding="utf-8") as f:
                    spec = f.read()
            s = json.loads(spec)
        except (ValueError, OSError):
            raise NtfError("--spec needs a JSON object or @path to a JSON file", EXIT_USAGE)
        if not isinstance(s, dict):
            raise NtfError("--spec needs a JSON object", EXIT_USAGE)
        s = dict(s)
        s.setdefault("v", 2)
    elif advanced or getattr(args, "multi", False) or buttons and len(buttons) > 3:
        s = dict(v=2, kind="choice", options=parse_choices(buttons))
        if getattr(args, "multi", False):
            s["multi"] = True
    else:
        return None  # preserve every v1-expressible request byte for byte
    if getattr(args, "expires", None):
        s["exp"] = int(now + duration_seconds(args.expires))
    return validate_schema(s, now=now, publishing=True)


def schema_actions(server, topic, request_id, schema, accept_reply, remind=False, allow_buttons=True, key=None):
    """Return the compatibility action list and the exact appended hint. Never alter v1 bytes."""
    s = dict(schema)
    validate_schema(s)
    options = s.get("options", [])
    simple = s["kind"] == "choice" and not s.get("multi", False)
    buttons = [(o["l"], o["k"]) for o in options]
    http = question_actions(topic_url(server, topic + ANSWERS_SUFFIX), request_id, buttons, key=key)
    if allow_buttons and simple and len(options) <= 3 and not remind and "exp" not in s and not any(o.get("d") for o in options):
        return http, ""
    hint = ""
    fallback_buttons = allow_buttons and simple and len(options) <= 2
    if s["kind"] == "choice" and not fallback_buttons:
        ending = ". Reply with the numbers, comma-separated." if s.get("multi") else ". Reply with the number."
        # Fit a readable fallback into the schema's 200-character hint limit even for 12 long labels.
        budget = max(1, (200 - len("Options: ") - len(ending) - sum(len(str(i)) + 3 for i in range(1, len(options)+1))) // len(options))
        labels = [o["l"] if len(o["l"]) <= budget else o["l"][:max(0,budget-1)] + "…" for o in options]
        hint = "Options: " + ", ".join(f"{i} {l}" for i,l in enumerate(labels,1)) + ending
    elif s["kind"] == "number":
        lo, hi = s.get("min"), s.get("max")
        bounds = f" from {lo} to {hi}" if lo is not None and hi is not None else f" at least {lo}" if lo is not None else f" at most {hi}" if hi is not None else ""
        step = s.get("step", 1)
        whole = step == 1 and (lo is None or lo == int(lo))
        hint = "Reply with a " + ("whole number" if whole else "number") + bounds
        if not whole:
            hint += f" in steps of {step}"
        hint += (f" ({s['unit']})" if s.get("unit") else "") + "."
    elif s["kind"] == "date":
        hint = "Reply with a " + {"date": "date like 2026-11-16.", "time": "time like 09:30.",
                                      "datetime": "datetime like 2026-11-16T09:30:00-08:00."}[s.get("mode", "datetime")]
    elif s["kind"] == "form":
        hint = "Reply with one line each: " + ", ".join(f"{f['l']}: …" for f in s["fields"])
        if len(hint) > 200:
            hint = "Reply with one line each: " + ", ".join(f"{f['k']}: …" for f in s["fields"])
        if len(hint) > 200:
            raise NtfError("form fallback hint exceeds 200 characters; shorten field labels or keys", EXIT_USAGE)
    s["reply"] = accept_reply
    if hint:
        s["hint"] = hint
    action = dict(action="view", label="Answer in notif", clear=False, url=SCHEMA_URL + "#ask-v2=" + encode_schema(s))
    actions = [action] + (http if fallback_buttons else [])
    if not fallback_buttons and accept_reply:
        actions.append(dict(action="view", label="Reply", clear=False,
                            url=SCHEMA_URL + "#reply-v1=" + urllib.parse.quote(topic_url(server, topic), safe="")))
    return actions, hint


def validate_answer(schema, body, structured=False):
    """Return (normalized value, valid). Invalid input remains available to callers as the raw body."""
    try:
        kind = schema["kind"]
        if not isinstance(body, str):
            return None, False
        text = body.strip()
        if kind == "choice":
            opts = schema["options"]
            # A complete free-reply label wins before comma-separated selection parsing.
            exact = [o["k"] for o in opts if text.casefold() in (o["k"].casefold(), o["l"].casefold())]
            tokens = [exact[0]] if not structured and len(exact) == 1 else text.split(",")
            selected = set()
            for token in tokens:
                token = token.strip()
                match = next((o["k"] for o in opts if o["k"] == token), None)
                if match is None and not structured:
                    if token.isascii() and token.isdigit() and 1 <= int(token) <= len(opts):
                        match = opts[int(token)-1]["k"]
                    else:
                        matches = [o["k"] for o in opts if token.casefold() in (o["k"].casefold(), o["l"].casefold())]
                        match = matches[0] if len(matches) == 1 else None
                if match is None or match in selected:
                    return None, False
                selected.add(match)
            ordered = [o["k"] for o in opts if o["k"] in selected]
            if schema.get("multi", False):
                return ordered, schema.get("min", 1) <= len(ordered) <= schema.get("max", len(opts))
            return (ordered[0], True) if len(ordered) == 1 else (None, False)
        if kind == "number":
            if not re.fullmatch(r"[+-]?(?:\d+(?:\.\d*)?|\.\d+)", text, flags=re.ASCII):
                return None, False
            value = decimal.Decimal(text)
            lo, hi = schema.get("min"), schema.get("max")
            if lo is not None and value < decimal.Decimal(str(lo)) or hi is not None and value > decimal.Decimal(str(hi)):
                return None, False
            delta = value - decimal.Decimal(str(lo if lo is not None else 0))
            step = decimal.Decimal(str(schema.get("step", 1)))
            n = (delta / step).to_integral_value()
            if abs(delta - n*step) > decimal.Decimal("1e-9"):
                return None, False
            result = int(value) if value == value.to_integral_value() else float(value)
            return result, _number(result)
        if kind == "date":
            mode = schema.get("mode", "datetime")
            value = _date_value(text, mode)
            for k in ("min", "max"):
                if k in schema:
                    bound = _date_value(schema[k], mode)
                    if k == "min" and value < bound or k == "max" and value > bound:
                        return None, False
            return text, True
        if kind == "text":
            return text, bool(text) and len(text) <= schema.get("max", 200)
        if kind == "form":
            if structured or text.startswith("{"):
                obj = json.loads(text)
                json_form = True
            else:
                obj = {}
                json_form = False
                for line in text.splitlines():
                    label, sep, value = line.partition(":")
                    matches = [f["k"] for f in schema["fields"] if label.strip().casefold() in (f["k"].casefold(), f["l"].casefold())]
                    if not sep or len(matches) != 1 or matches[0] in obj:
                        return None, False
                    obj[matches[0]] = value.strip()
            if not isinstance(obj, dict) or set(obj) - {f["k"] for f in schema["fields"]}:
                return None, False
            result = {}
            for f in schema["fields"]:
                value = obj.get(f["k"])
                if value is None or value == "":
                    if f.get("opt", False):
                        continue
                    return None, False
                if f["kind"] == "number":
                    if json_form and not _number(value):
                        return None, False
                    value = str(value)
                if not isinstance(value, str):
                    return None, False
                value, valid = validate_answer(f, value, structured=json_form)
                if not valid:
                    return None, False
                result[f["k"]] = value
            return result, True
    except (ValueError, TypeError, KeyError, OverflowError, decimal.InvalidOperation):
        pass
    return None, False


def agent_tags(tags, name=None):
    if name is None:
        return tags
    name = name.strip()
    if not re.fullmatch(r"[A-Za-z0-9 ._-]{1,32}", name):
        raise NtfError("agent name must be 1-32 letters, digits, spaces, . _ or -", EXIT_USAGE)
    return ["@" + name] + [t for t in tags if not t.startswith("@")]


def check_avatar(url):
    if url and (urllib.parse.urlsplit(url).scheme != "https" or not urllib.parse.urlsplit(url).hostname):
        raise NtfError("--avatar must be an https URL", EXIT_USAGE)
    return url


def ledger_path():
    return os.path.join(os.path.dirname(config_path()), "asks.jsonl")


def _ledger_rows(path):
    try:
        with open(path, encoding="utf-8") as f:
            rows = []
            for line in f:
                try:
                    row = json.loads(line)
                    if isinstance(row, dict):
                        rows.append(row)
                except ValueError:
                    continue
            return rows
    except OSError:
        return []


def record_ask(entry, path=None, now=None):
    """The status ledger is optional: a local write failure must never abandon a published ask."""
    try:
        _record_ask(entry, path=path, now=now)
    except OSError:
        sys.stderr.write("ntf: could not save the local ask ledger; status may need --topic and --server\n")


def _lock_exclusive(f):
    """Block until this process holds the lock on open file f; the lock ends when f is closed."""
    if fcntl:
        fcntl.flock(f, fcntl.LOCK_EX)
        return
    f.seek(0)
    while True:  # msvcrt.LK_LOCK gives up after about 10 s; keep waiting like flock does
        try:
            msvcrt.locking(f.fileno(), msvcrt.LK_LOCK, 1)
            return
        except OSError as e:
            if e.errno not in (errno.EDEADLK, errno.EACCES):
                raise


def _record_ask(entry, path=None, now=None):
    """Merge the ask/final result under a process lock; private, atomic, pruned at 30 days."""
    path = path or ledger_path()
    now = time.time() if now is None else now
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with os.fdopen(os.open(path + ".lock", os.O_RDWR | os.O_CREAT, 0o600), "a") as lock:
        _lock_exclusive(lock)
        rows = {r["id"]: r for r in _ledger_rows(path) if r.get("id") and now-r.get("asked_at", 0) <= 30*86400}
        rows[entry["id"]] = dict(rows.get(entry["id"], {}), **entry)
        rows = [r for r in rows.values() if now-r.get("asked_at", 0) <= 30*86400]
        for row in rows:
            if row.get("e2e") and row.get("final"):
                final = row["final"]
                if isinstance(final.get("answer"), dict):  # keep whether it was authenticated, not its text
                    final = dict(final, answer_authenticated=final["answer"].get("authenticated") is True,
                                 answer_message_id=final["answer"].get("message_id"))
                row["final"] = {k: v for k, v in final.items() if k != "answer"}
        fd, tmp = tempfile.mkstemp(prefix=".asks-", dir=os.path.dirname(path))
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                for r in rows:
                    f.write(compact_json(r) + "\n")
            os.replace(tmp, path)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)


def find_ask(request_id, path=None):
    return next((r for r in reversed(_ledger_rows(path or ledger_path())) if r.get("id") == request_id), None)


def fold_status(entry, events, now=None, retention_seconds=43200, authenticated_ids=None, require_authenticated=False,
                encrypted=None, key=None):
    """Fold only evidence linked to this sequence. Cached observed terminal results outlive server retention."""
    now = time.time() if now is None else now
    authenticated_ids = authenticated_ids or {}
    encrypted = bool(entry.get("e2e")) if encrypted is None else encrypted
    rid, topic = entry["id"], entry["topic"]
    out = dict(id=rid, topic=topic, server=entry["server"], state="unknown", asked_at=entry.get("asked_at"),
               reminders_sent=0, withdrawn=False, expired=False, devices=0, retention_seconds=retention_seconds)
    cached = entry.get("final") or {}
    cached_auth = (cached.get("answer") or {}).get("authenticated", cached.get("answer_authenticated"))
    # E2E strict: a cached answer counts only if it was recorded as authenticated (older ledgers did not say).
    drop = ("answer", "answered_at", "acked_at", "answer_authenticated") if require_authenticated and \
        ("answer" in cached or cached.get("answered_at") is not None) and cached_auth is not True else ()
    for k in ("seen_at", "answered_at", "acked_at", "answer", "reminders_sent", "withdrawn", "settled_at",
              "answer_authenticated", "answer_message_id", "dismissed_at", "devices", "delivered_at"):
        if k in cached and k not in drop:
            out[k] = cached[k]
    # A saved authenticated answer is final: no later event replaces it, even a replay seen by another process after
    # the original aged out. Only the same message may fill in the text the ledger does not keep.
    locked = None
    if cached_auth is True and not drop and ("answer" in cached or cached.get("answered_at") is not None):
        locked = (cached.get("answer") or {}).get("message_id") or cached.get("answer_message_id") or ""
    schema = entry.get("schema")
    buttons = [(o["l"], o["k"]) for o in (schema or {}).get("options", [])]
    # v1 ledger carries its offered buttons too. Without a ledger, accept any linked button, unvalidated.
    buttons = entry.get("buttons") or buttons
    seen = set()
    question_seen = False
    deliveries = Deliveries(topic, rid)
    for m in sorted(events, key=lambda m: m.get("time", 0)):
        if m.get("topic") not in (topic, topic + ANSWERS_SUFFIX) or deliveries.add(m):
            continue
        seq = m.get("sequence_id")
        if seq == rid and m.get("topic") == topic:
            event, tags = m.get("event"), m.get("tags", [])
            if event == "message_delete":
                out["withdrawn"] = True
            elif event == "message_clear":
                out["seen_at"] = m.get("time")
            elif event == "message" and AGENT_TAG in tags and DISMISS_TAG not in tags:
                if ACK_TAG in tags:
                    out["acked_at"] = m.get("time")
                elif m.get("actions") or m.get("id") == entry.get("message_id"):
                    question_seen = True
                    if out["asked_at"] is None:
                        out["asked_at"] = m.get("time")
                    out["reminders_sent"] = max([out["reminders_sent"]] + [
                        int(t[len(REMINDER_PREFIX):]) for t in tags if re.fullmatch(REMINDER_PREFIX + "[1-3]", t)])
                    for a in m.get("actions", []):
                        if "#ask-v2=" in a.get("url", ""):
                            try:
                                s = decode_schema(a["url"].split("#ask-v2=", 1)[1])
                                out["reminders_sent"] = max(out["reminders_sent"], s.get("rem", 0))
                            except NtfError:
                                pass
                elif question_seen or entry.get("asked_at") is not None and m.get("time", 0) > entry["asked_at"]:
                    out["settled_at"] = m.get("time")
        a = match_answer(m, topic, rid, buttons, True, seen, schema=schema, linked_only=True,
                         authenticated=authenticated_ids.get(m.get("id"), False), asked_at=out["asked_at"],
                         encrypted=encrypted, key=key)
        if a and require_authenticated and a["kind"] != "withdrawn" and not a.get("authenticated"):
            a = None  # E2E strict: an unauthenticated answer never answers the question
        if a and a["kind"] == "dismissed":
            # The person cleared it from Waiting on you (notif 1.33). Not an answer: a later one still wins.
            if out.get("dismissed_at") is None:
                out["dismissed_at"] = a.get("time")
            continue
        if a and a["kind"] != "withdrawn":
            if locked is not None:
                if locked and a.get("message_id") == locked:
                    out["answer"] = a
                continue
            if (out.get("answer") or {}).get("authenticated") is True:
                continue  # the first authenticated answer wins
            if a.get("time", 0) >= (out.get("answered_at") or 0):
                out["answer"] = a
                out["answered_at"] = a.get("time")
                out["answer_authenticated"] = a.get("authenticated") is True
    if len(deliveries.marks) >= out["devices"]:  # fewer than the ledger saw: the rest aged out on the server
        out.update(deliveries.fields())
    exp = entry.get("exp") or (schema or {}).get("exp")
    out["expired"] = exp is not None and now > exp
    if out["withdrawn"]:
        state = "withdrawn"
    elif (out.get("answer") or out.get("answered_at") is not None) and out.get("acked_at") is not None:
        state = "acked"
    elif out.get("answer") or out.get("answered_at") is not None:
        state = "answered"
    elif out.get("dismissed_at") is not None:
        state = "dismissed"
    elif out.get("settled_at") is not None:
        state = "settled"
    elif not question_seen and (out["asked_at"] is None or now-out["asked_at"] > retention_seconds):
        state = "seen" if out.get("seen_at") is not None else "unknown"
    elif out["expired"]:
        state = "expired"
    elif out.get("seen_at") is not None:
        state = "seen"
    else:
        state = "pending"
    out["state"] = state
    return out


def question_status(client, topic, request_id, now=None):
    entry = find_ask(request_id, path=getattr(client, "ledger_file", None)) or dict(id=request_id, topic=topic, server=client.server, asked_at=None, schema=None)
    topic = entry["topic"]
    if entry.get("e2e") and not getattr(client, "topic_password", None):
        raise NtfError("this question is encrypted; set NTF_TOPIC_PASSWORD or --password-file", EXIT_USAGE)
    caps = client.capabilities()
    retention = caps.get("agent_retention_seconds", 43200)
    if type(retention) is not int or retention <= 0:
        retention = 43200
    since = str(max(0, int(entry["asked_at"])-1)) if entry.get("asked_at") is not None else "all"
    events = client.poll([topic, topic + ANSWERS_SUFFIX], since)
    decoded = [client.decode_answer(m) if hasattr(client, "decode_answer") else (m, False) for m in events]
    decoded = [(m, verified) for m, verified in decoded if m is not None]
    out = fold_status(entry, [m for m, _ in decoded], now=now, retention_seconds=retention,
                      authenticated_ids={m.get("id"): verified for m, verified in decoded},
                      require_authenticated=getattr(client, "e2e_strict", False),
                      encrypted=bool(getattr(client, "topic_password", None)),
                      key=answer_mac_key(client, topic))
    out["undecryptable"] = getattr(client, "undecryptable", 0)
    if entry.get("asked_at") is not None and out["state"] not in ("pending", "seen", "unknown"):
        record_ask(dict(entry, final=out), now=now, path=getattr(client, "ledger_file", None))
    return out


def withdraw_question(client, topic, request_id):
    if not request_id or not TOPIC_RE.fullmatch(request_id):
        raise NtfError("invalid request id", EXIT_USAGE)
    with client._request("DELETE", topic_url(client.server, topic) + "/" + request_id) as r:
        r.read()
    entry = find_ask(request_id, path=getattr(client, "ledger_file", None))
    if entry:
        final = dict(entry.get("final") or {}, state="withdrawn", withdrawn=True)
        record_ask(dict(entry, final=final), path=getattr(client, "ledger_file", None))
    return dict(id=request_id, topic=topic, state="withdrawn")


def new_request_id():
    return secrets.token_hex(8)


def parse_buttons(specs):
    """'Label' or 'Label=answer'. Default: Approve / Reject."""
    if not specs:
        return [("Approve", "approve"), ("Reject", "reject")]
    out = []
    for spec in specs:
        label, sep, answer = str(spec).partition("=")
        label = label.strip()
        answer = (answer if sep else label).strip().lower()
        answer = re.sub(r"\s+", "-", answer)
        if not label or not re.fullmatch(r"[A-Za-z0-9_.\-]{1,40}", answer):
            raise NtfError(f"invalid button {spec!r}: use Label or Label=answer (answer: letters, digits, - _ .)",
                           EXIT_USAGE)
        if answer in (a for _, a in out):
            raise NtfError(f"two buttons share the answer {answer!r}", EXIT_USAGE)
        out.append((label, answer))
    if len(out) > 12:
        raise NtfError("offer at most 12 choices (up to 3 use legacy action buttons).",
                       EXIT_USAGE)
    return out


def question_actions(answers_url, request_id, buttons, key=None):
    """`key` (encrypted topics, from ntf 0.7.1): each body carries answer_key(...) instead of the bare answer."""
    return [{"action": "http", "label": label, "url": answers_url, "method": "POST",
             "headers": {"Content-Type": "text/plain"},
             "body": f"reply:{request_id}:{answer_key(key, request_id, answer) if key else answer}", "clear": True}
            for label, answer in buttons]


# ---------------------------------------------------------------- topic invitations (topic-v1, from ntf 0.8.0)
# An invitation is an ordinary message on a topic the person already follows (the carrying topic). notif 1.40 and
# later show it as an invitation with Join and Dismiss; stock ntfy and older notif show the plain text and buttons.
# The answer is a message on the carrying topic tagged re-<request id>,ans with body join or dismiss, priority 1.

INVITE_URL = SCHEMA_URL + "#topic-v1="
INVITE_LIMIT = 1024          # UTF-8 bytes of the compact JSON
INVITE_SERVER_MAX = 200
INVITE_NAME_MAX = 40
INVITE_NOTE_MAX = 200
INVITE_ANSWER_TAG = "ans"
INVITE_ANSWERS = ("join", "dismiss")
_LINE_BREAKS = re.compile(r"[\r\n  \u0085]")
# Emoji that show as emoji without U+FE0F although they sit below U+1F000 (Unicode Emoji_Presentation=Yes).
_BMP_EMOJI = (r"⌚⌛⏩-⏬⏰⏳◽◾☔☕♈-♓♿⚓⚡"
              r"⚪⚫⚽⚾⛄⛅⛎⛔⛪⛲⛳⛵⛺⛽✅✊"
              r"✋✨❌❎❓-❕❗➕-➗➰➿⬛⬜⭐⭕")
_BMP_TEXT_EMOJI = (r"©®‼⁉™ℹ↔-↙↩↪⌚-⏿Ⓜ▪-◾"
                   r"☀-➿⤴⤵⬅-⭕〰〽㊗㊙")
_EMOJI_UNIT = (r"(?:[\U0001F1E6-\U0001F1FF]{2}"                      # a flag (two regional indicators)
               r"|[0-9#*]️?⃣"                              # a keycap
               r"|(?:[" + _BMP_EMOJI + r"\U0001F000-\U0001F1E5\U0001F200-\U0001FAFF]️?"
               r"|[" + _BMP_TEXT_EMOJI + r"]️)"                 # text-default emoji need U+FE0F
               r"[\U0001F3FB-\U0001F3FF]?(?:[\U000E0020-\U000E007E]+\U000E007F)?)")
_EMOJI_RE = re.compile(_EMOJI_UNIT + r"(?:‍" + _EMOJI_UNIT + r"){0,9}")


def invite_server(server):
    """The server as an invitation carries it: an absolute http(s) URL with a host, an optional port and path prefix,
    lowercase host, no trailing slash, no user, password, query or fragment, at most 200 characters."""
    raw = str(server or "").strip()
    hint = "use a URL like https://ntfy.sh or https://ntfy.example.com/prefix"
    if not raw:
        raise NtfError("no server for the invitation; " + hint, EXIT_USAGE)
    if "://" not in raw:
        raw = "https://" + raw
    if re.search(r"\s", raw):
        raise NtfError(f"invalid server {raw!r}: it contains spaces; " + hint, EXIT_USAGE)
    if "?" in raw or "#" in raw:
        raise NtfError("the invited server or topic URL has a query or fragment (?... or #...); invitations carry "
                       "neither, so a token in the URL never travels. Pass just the server and topic, like "
                       "ntfy.sh/build-alerts", EXIT_USAGE)
    try:
        parts = urllib.parse.urlsplit(raw)
        port = parts.port
    except ValueError:
        raise NtfError(f"invalid server {raw!r}: bad port; " + hint, EXIT_USAGE)
    scheme = parts.scheme.lower()
    if scheme not in ("http", "https"):
        raise NtfError(f"invalid server {raw!r}: only http and https servers can be invited; " + hint, EXIT_USAGE)
    if "@" in parts.netloc:
        raise NtfError("the invited server URL has a user or password in it (user:pass@host). An invitation never "
                       "carries credentials: pass the server without them; the person signs in to that server in "
                       "the app.", EXIT_USAGE)
    host = parts.hostname
    if not host:
        raise NtfError(f"invalid server {raw!r}: no host; " + hint, EXIT_USAGE)
    if port == 0:
        raise NtfError(f"invalid server {raw!r}: bad port; " + hint, EXIT_USAGE)
    if "//" in parts.path or any(seg in (".", "..") for seg in parts.path.split("/")):
        raise NtfError(f"invalid server {raw!r}: the path has an empty, '.' or '..' part; " + hint, EXIT_USAGE)
    netloc = (f"[{host}]" if ":" in host else host) + (f":{port}" if port is not None else "")
    out = f"{scheme}://{netloc}{parts.path.rstrip('/')}"
    if len(out) > INVITE_SERVER_MAX:
        raise NtfError(f"the invited server URL is {len(out)} characters; the limit is {INVITE_SERVER_MAX}", EXIT_USAGE)
    return out


def check_invite_topic(topic):
    if not isinstance(topic, str) or not TOPIC_RE.match(topic) or topic in RESERVED_TOPICS:
        raise NtfError(f"invalid invited topic {topic!r}: use 1-64 letters, digits, '-' or '_', not a reserved name "
                       f"({', '.join(sorted(RESERVED_TOPICS))}).", EXIT_USAGE)
    return topic


def invite_target(spec, default_server):
    """'server/topic', a topic URL, or a bare topic on default_server -> (server, topic)."""
    spec = str(spec or "").strip()
    if not spec:
        raise NtfError("name the topic to invite to: a topic, server/topic or a topic URL", EXIT_USAGE)
    if "://" not in spec and "/" not in spec:
        if "." in spec and not TOPIC_RE.match(spec):
            raise NtfError(f"{spec!r} looks like a server; add the topic, like {spec}/build-alerts", EXIT_USAGE)
        return invite_server(default_server), check_invite_topic(spec)
    scheme, rest = spec.split("://", 1) if "://" in spec else ("https", spec)
    if "?" in rest or "#" in rest:
        invite_server(scheme + "://" + rest)  # raises the query/fragment error
    rest = rest.rstrip("/")
    if "/" not in rest:
        raise NtfError(f"{spec!r} names a server but no topic; add the topic, like {spec.rstrip('/')}/build-alerts",
                       EXIT_USAGE)
    base, topic = rest.rsplit("/", 1)
    server = invite_server(scheme + "://" + base)
    return server, check_invite_topic(topic)


def check_icon(icon):
    if not isinstance(icon, str) or not _EMOJI_RE.fullmatch(icon):
        raise NtfError(f"invalid icon {icon!r}: use exactly one emoji, like 🔔 (text symbols need their emoji form)",
                       EXIT_USAGE)
    return icon


def build_invite(server, topic, name=None, note=None, icon=None):
    """The topic-v1 object, keys in contract order, validated; raises NtfError(EXIT_USAGE) with the fix."""
    inv = {"v": 1, "server": invite_server(server), "topic": check_invite_topic(topic)}
    if name is not None:
        if not isinstance(name, str):
            raise NtfError("--name must be text", EXIT_USAGE)
        name = name.strip()
        if not 1 <= len(name) <= INVITE_NAME_MAX or _LINE_BREAKS.search(name) or _CONTROL_RE.search(name) or "\t" in name:
            raise NtfError(f"--name must be 1-{INVITE_NAME_MAX} characters on one line (got {len(name)})", EXIT_USAGE)
        inv["name"] = name
    if icon is not None:
        inv["icon"] = check_icon(icon.strip() if isinstance(icon, str) else icon)
    if note is not None:
        if not isinstance(note, str):
            raise NtfError("--note must be text", EXIT_USAGE)
        note = note.strip()
        if not 1 <= len(note) <= INVITE_NOTE_MAX or _CONTROL_RE.search(note):
            raise NtfError(f"--note must be 1-{INVITE_NOTE_MAX} characters without control characters (got {len(note)})",
                           EXIT_USAGE)
        inv["note"] = note
    size = len(compact_json(inv).encode("utf-8"))
    if size > INVITE_LIMIT:
        raise NtfError(f"the invitation is {size} bytes; the limit is {INVITE_LIMIT}. Shorten --note or --name.",
                       EXIT_USAGE)
    return inv


def encode_invite(inv):
    inv = build_invite(inv["server"], inv["topic"], inv.get("name"), inv.get("note"), inv.get("icon"))
    return base64.urlsafe_b64encode(compact_json(inv).encode("utf-8")).decode("ascii").rstrip("=")


def decode_invite(encoded):
    """Read a #topic-v1= fragment as notif does: unknown keys are ignored, any other version is refused."""
    try:
        if len(encoded) > 2048 or not re.fullmatch(r"[A-Za-z0-9_-]+", encoded):
            raise ValueError()
        raw = base64.b64decode(encoded + "=" * (-len(encoded) % 4), altchars=b"-_", validate=True)
        if len(raw) > INVITE_LIMIT:
            raise ValueError()
        data = json.loads(raw.decode("utf-8"))
        if not isinstance(data, dict):
            raise ValueError()
    except (ValueError, UnicodeError, binascii.Error):
        raise NtfError("invalid topic-v1 fragment", EXIT_USAGE)
    if data.get("v") != 1 or type(data.get("v")) is not int:
        raise NtfError(f"unknown topic invitation version {data.get('v')!r}; this ntf reads v 1", EXIT_USAGE)
    if data.get("server") != invite_server(data.get("server")):
        raise NtfError("invalid topic-v1 server (not in canonical form)", EXIT_USAGE)
    return build_invite(data["server"], data.get("topic"), data.get("name"), data.get("note"), data.get("icon"))


def invite_text(inv):
    """(title, message) readable on stock ntfy and on notif before 1.40."""
    title = "New topic: " + inv.get("name", inv["topic"])
    note = inv.get("note")
    message = ((note + "\n\n") if note else "") + (f"Topic: {inv['topic']}\nServer: {inv['server']}\n"
                                                   f"To join, subscribe to {inv['topic']} on {inv['server']}.")
    return title, message


def invite_actions(carrying_url, request_id, inv, encrypted=False):
    """Join in notif (view), then Join / Dismiss (http, posted to the carrying topic) unless the carrying topic is
    encrypted: those bodies would travel in plaintext there."""
    actions = [{"action": "view", "label": "Join in notif", "clear": False, "url": INVITE_URL + encode_invite(inv)}]
    if not encrypted:
        for label, body in (("Join", "join"), ("Dismiss", "dismiss")):
            actions.append({"action": "http", "label": label, "url": carrying_url, "method": "POST",
                            "headers": {"X-Tags": f"{REPLY_TAG_PREFIX}{request_id},{INVITE_ANSWER_TAG}",
                                        "X-Priority": "1"},
                            "body": body, "clear": True})
    return actions


def send_invite(client, carrying_topic, inv, request_id=None):
    """Publish the invitation on carrying_topic. Never carries the client's token, user or password."""
    request_id = request_id or new_request_id()
    encrypted = bool(getattr(client, "topic_password", None))
    title, message = invite_text(inv)
    actions = invite_actions(topic_url(invite_server(client.server), carrying_topic), request_id, inv, encrypted)
    sent = client.publish(carrying_topic, message, title=title, actions=actions, sequence_id=request_id)
    out = {"id": sent.get("id"), "sequence_id": request_id, "server": inv["server"], "topic": inv["topic"],
           "url": topic_url(inv["server"], inv["topic"]), "encrypted": encrypted, "buttons": not encrypted}
    for k in ("name", "icon", "note"):
        if k in inv:
            out[k] = inv[k]
    return out


def invite_line(res):
    return (f"invited to {res['url']} (request id {res['sequence_id']}); the answer arrives on the carrying topic "
            f"tagged {REPLY_TAG_PREFIX}{res['sequence_id']},{INVITE_ANSWER_TAG} with body join or dismiss")



def reply_target(msg):
    """The question a written reply names with its `re-<sequence_id>` tag, or None for an untagged one."""
    for t in msg.get("tags") or []:
        if isinstance(t, str) and t.startswith(REPLY_TAG_PREFIX) and len(t) > len(REPLY_TAG_PREFIX):
            return t[len(REPLY_TAG_PREFIX):]
    return None


def bound_to_question(msg, request_id, authenticated, asked_at):
    """An answer is authenticated only when it decrypted with the topic key (`authenticated`), its encrypted payload
    names this question (inner `re-<request id>`; decode_answer never keeps outer tags), and the server received it
    no earlier than the question, so an old encrypted reply cannot be replayed into a new ask."""
    return bool(authenticated) and reply_target(msg) == request_id and asked_at is not None \
        and isinstance(msg.get("time"), (int, float)) and msg["time"] >= asked_at


def is_dismissal(msg, topic, request_id, authenticated=False, asked_at=None, encrypted=False):
    """notif 1.33's dismissed receipt for this question: on its topic, tagged agent + dis + re-<request id>. On an
    encrypted topic it counts only when those tags came from the ciphertext and it is not older than the question."""
    tags = msg.get("tags") or []
    if msg.get("event") != "message" or msg.get("topic") != topic or AGENT_TAG not in tags or DISMISS_TAG not in tags:
        return False
    if encrypted:
        return bound_to_question(msg, request_id, authenticated, asked_at)
    return reply_target(msg) == request_id


def delivery_mark(msg, topic, request_id):
    """The mark of the device that confirms having received message `request_id`, or None for any other event."""
    if msg.get("event") != "message" or msg.get("topic") != topic + ANSWERS_SUFFIX:
        return None
    m = DELIVERED_RE.fullmatch(str(msg.get("message") or "").strip())
    return m.group(2) if m and m.group(1) == request_id else None


def is_delivery(msg):
    """A device's confirmation that a message arrived: nothing the person wrote or tapped."""
    return str(msg.get("topic")).endswith(ANSWERS_SUFFIX) and DELIVERED_TAG in (msg.get("tags") or [])


class Deliveries:
    """The devices that confirmed one message: each counts once, however often its confirmation is read."""

    def __init__(self, topic, request_id):
        self.topic, self.request_id, self.marks, self.first = topic, request_id, set(), None

    def add(self, msg):
        """True when `msg` is the confirmation of a device not heard from before."""
        mark = delivery_mark(msg, self.topic, self.request_id)
        if mark is None or mark in self.marks:
            return False
        self.marks.add(mark)
        when = msg.get("time")
        if isinstance(when, (int, float)):
            self.first = when if self.first is None else min(self.first, when)
        return True

    def fields(self):
        return dict(devices=len(self.marks), **({} if self.first is None else {"delivered_at": self.first}))


def topic_confirms(client, topic):
    """Whether a device confirmed an earlier question on this topic, going by the local ledger. Without that, silence
    may only mean an app older than notif 1.42."""
    return any(r.get("topic") == topic and r.get("server") == client.server and (r.get("final") or {}).get("devices")
               for r in _ledger_rows(getattr(client, "ledger_file", None) or ledger_path()))


def devices_text(devices):
    return f"{devices} device" + ("" if devices == 1 else "s")


def wait_for_delivery(client, topic, sent, timeout, poll_interval=None, clock=time.monotonic):
    """Wait until a device confirms the message just published; returns the Deliveries, empty when none did in time."""
    got, found = Deliveries(topic, sent.get("sequence_id") or sent.get("id")), threading.Event()

    def heard(m):
        if got.add(m):
            found.set()

    since = sent.get("time")
    wait_for_answer(client, topic, got.request_id, [], False, set(), str(max(0, int(since) - 1)) if since else "all",
                    timeout, poll_interval=poll_interval, cancel=found, on_event=heard, clock=clock)
    return got


def match_answer(msg, topic, request_id, buttons, accept_reply, seen, schema=None, linked_only=False,
                 authenticated=False, asked_at=None, encrypted=False, key=None):
    """Decide whether one event answers the question. Pure, so it can be tested alone.

    Returns a dict for an answer, or None. Adds the id to `seen` so each message counts once:
    Timestamp cursors on ntfy also return messages from the same second before the question.
    A written reply tagged `re-<another id>` answers another question and is skipped; an untagged one (the
    compose sheet) is taken, since nothing in it says which question it answers.
    `authenticated` says the message decrypted with the topic key; the result is authenticated only if it is also
    bound to this question and not older than `asked_at` (bound_to_question).
    A dismissed receipt (is_dismissal; `encrypted` says the topic is encrypted) returns kind "dismissed", never an
    answer.
    From ntf 0.7.1, on an encrypted topic a button answer counts only with this question's key (answer_key, checked
    with `key`); it maps back to the plain answer and is authenticated, since only someone who could decrypt the
    question knows the key. A bare or wrongly keyed body there is not an answer at all.
    """
    if msg.get("event") == "message_delete" and msg.get("topic") == topic and msg.get("sequence_id") == request_id:
        return {"kind": "withdrawn", "message_id": msg.get("id"), "time": msg.get("time")}
    if msg.get("event") != "message":
        return None
    mid = msg.get("id")
    if not mid or mid in seen:
        return None
    seen.add(mid)
    if is_dismissal(msg, topic, request_id, authenticated, asked_at, encrypted):
        return {"kind": "dismissed", "message_id": mid, "time": msg.get("time"), "authenticated": bool(authenticated)}
    allowed = {a for _, a in buttons}
    if msg.get("topic") == topic + ANSWERS_SUFFIX:
        prefix = f"reply:{request_id}:"
        text = (msg.get("message") or "").strip()
        if not text.startswith(prefix):
            return None
        answer = text[len(prefix):]
        if encrypted:
            answer = unkey_answer(key, request_id, answer)
            if answer is None:
                return None
        if answer in allowed or schema or linked_only and not buttons:
            out = {"kind": "button", "answer": answer, "message_id": mid, "time": msg.get("time")}
            return validated_result(out, schema, authenticated=encrypted)
        return None
    if msg.get("topic") == topic and "ans" in (msg.get("tags") or []):
        if reply_target(msg) != request_id or AGENT_TAG in (msg.get("tags") or []):
            return None
        out = dict(kind="structured", answer=msg.get("message") or "", message_id=mid,
                   time=msg.get("time"), reply_to=request_id)
        return validated_result(out, schema, authenticated=bound_to_question(msg, request_id, authenticated, asked_at))
    if msg.get("topic") == topic and accept_reply and AGENT_TAG not in (msg.get("tags") or []):
        target = reply_target(msg)
        if target is not None and target != request_id:
            return None
        out = {"kind": "reply", "answer": msg.get("message") or "", "message_id": mid, "time": msg.get("time")}
        if target is not None:
            out["reply_to"] = target
        if linked_only and target is None:
            return None
        if is_default_body(msg):
            out["default_body"] = True  # "You received a file: NAME" is ntfy's text, not the person's
        if msg.get("attachment"):
            out["attachment"] = msg["attachment"]
        return validated_result(out, schema, authenticated=bound_to_question(msg, request_id, authenticated, asked_at))
    return None


def validated_result(out, schema, authenticated=False):
    out["authenticated"] = authenticated
    if schema:
        value, valid = validate_answer(schema, out["answer"], structured=out["kind"] == "structured")
        out.update(type=schema["kind"], value=value, valid=valid)
    else:
        out["valid"] = None  # no schema: do not claim validation
    return out


def answer_text(res):
    """The answer as one line, the same whichever app answered: a valid typed answer prints in the form notif 1.27's
    answer form sends it (choice key, keys comma-separated, form JSON); anything else prints as written."""
    value = res.get("value")
    if not res.get("type") or not res.get("valid") or value is None:
        return res.get("answer", "")
    if isinstance(value, list):
        return ",".join(value)
    if isinstance(value, str):
        return value
    return compact_json(value)


def fallback_note(res):
    """Say when a typed question was answered by a written reply (notif before 1.27 and other ntfy apps answer so)."""
    if res.get("kind") != "reply" or not res.get("type"):
        return None
    note = "answered by a written reply, not notif's answer form (notif before 1.27, or another ntfy app)"
    shown = answer_text(res)
    if shown != res.get("answer"):
        note += f"; read {res.get('answer')!r} as {shown!r}"
    return note


def answer_status(answer, reject_answers):
    if answer is None:
        return "timeout"
    if answer["kind"] in ("withdrawn", "dismissed"):
        return answer["kind"]
    if answer["kind"] == "button" and answer["answer"] in reject_answers:
        return "rejected"
    return "answered"


def wait_for_answer(client, topic, request_id, buttons, accept_reply, seen, since, timeout, poll_interval=None,
                    cancel=None, on_tick=None, clock=time.monotonic, schema=None, strict=False, wake_at=None, on_event=None, on_answer=None,
                    asked_at=None, require_authenticated=False, linked_only=False, accept=None):
    """`require_authenticated` (E2E strict): an answer that is not authenticated never resolves the wait and does not
    stop reminders; a withdrawal still does. A dismissed receipt (notif 1.33) ends the wait as kind "dismissed"."""
    def gate(a):
        if a and require_authenticated and a["kind"] != "withdrawn" and not a.get("authenticated"):
            return None
        # `accept`: the caller's test of an answer; one it refuses is ignored (no ack, no end of the wait).
        if a and accept and a["kind"] not in ("withdrawn", "dismissed") and not accept(a):
            return None
        return a

    encrypted = bool(getattr(client, "topic_password", None))
    key = answer_mac_key(client, topic)

    deadline = clock() + timeout
    topics = [topic, topic + ANSWERS_SUFFIX]
    backoff = 1
    while True:
        remaining = deadline - clock()
        if remaining <= 0 or (cancel and cancel.is_set()):
            return None
        try:
            if poll_interval:
                for m in client.poll(topics, since):
                    m, authenticated = client.decode_answer(m) if hasattr(client, "decode_answer") else (m, False)
                    if m is None:
                        continue
                    if on_event:
                        on_event(m)
                    a = gate(match_answer(m, topic, request_id, buttons, accept_reply, seen, schema=schema,
                                          authenticated=authenticated, asked_at=asked_at, encrypted=encrypted,
                                          linked_only=linked_only, key=key))
                    if a and on_answer:
                        on_answer(a)
                    if a and (not strict or a.get("valid") is not False):
                        return a
                wait = min(poll_interval, max(0.0, deadline - clock()))
                if wake_at:
                    wait = min(wait, max(0.0, wake_at() - clock()))
                if cancel:
                    cancel.wait(wait)
                else:
                    time.sleep(wait)
            else:
                # Short slices notice cancellation and reminders; reconnects replay from the ask timestamp,
                # and `seen` drops what was already handled.
                slice_end = min(deadline, clock() + (5.0 if cancel else 300.0), wake_at() if wake_at else deadline)
                for m in client.stream(topics, since, slice_end, clock=clock):
                    m, authenticated = client.decode_answer(m) if hasattr(client, "decode_answer") else (m, False)
                    if m is None:
                        continue
                    if on_event:
                        on_event(m)
                    a = gate(match_answer(m, topic, request_id, buttons, accept_reply, seen, schema=schema,
                                          authenticated=authenticated, asked_at=asked_at, encrypted=encrypted,
                                          linked_only=linked_only, key=key))
                    if a and on_answer:
                        on_answer(a)
                    if a and (not strict or a.get("valid") is not False):
                        return a
                    if cancel and cancel.is_set():
                        return None
            backoff = 1
        except (socket.timeout, TimeoutError):
            pass
        except NtfError as e:
            if getattr(e, "status", None) in (400, 401, 403, 404):
                raise
            delay = backoff
            ra = getattr(e, "retry_after", None)
            if ra and str(ra).isdigit():
                delay = int(ra)
            backoff = min(backoff * 2, 30)
            delay = min(delay, max(0.0, deadline - clock()))
            sys.stderr.write(f"ntf: {e}; retrying in {delay:.0f}s\n")
            if cancel:
                cancel.wait(delay)
            else:
                time.sleep(delay)
        except (ValueError, OSError) as e:
            sys.stderr.write(f"ntf: connection dropped ({e}); reconnecting\n")
            time.sleep(min(backoff, max(0.0, deadline - clock())))
            backoff = min(backoff * 2, 30)
        if on_tick:
            on_tick(max(0.0, deadline - clock()))


def human_duration(seconds):
    seconds = max(0, int(round(seconds)))
    if seconds < 60:
        return f"{seconds} sec"
    if seconds < 3600:
        return f"{round(seconds / 60)} min"
    hours, minutes = divmod(round(seconds / 60), 60)
    return f"{hours} h" + (f" {minutes} min" if minutes else "")


def ack_line(answer, buttons):
    """The ack body `ntf ask` sends for an answer. A typed reply is never echoed back."""
    if answer and answer["kind"] == "button":
        label = next((l for l, a in buttons if a == answer["answer"]), answer["answer"])
        return f"\u2713 Got: {label}"
    if answer:
        return "\u2713 Got your reply"
    return DEFAULT_ACK


def send_ack(client, topic, request_id, note=None):
    """Confirm on the question's sequence that the agent got the answer. Priority 1, so a client that doesn't know
    the `ack` tag stays quiet too. A later ack on the same sequence replaces the note."""
    if not request_id or not TOPIC_RE.fullmatch(str(request_id)):
        raise NtfError("request id may only use letters, digits, - and _ (up to 64)", EXIT_USAGE)
    return client.publish(topic, (note or "").strip() or DEFAULT_ACK, priority=1, tags=[AGENT_TAG, ACK_TAG],
                          sequence_id=request_id)


def outcome_line(answer, buttons, timeout, interrupted=False):
    """The line the person sees once the agent stops waiting: the ack body for an answer, else why it stopped."""
    if answer and answer["kind"] == "dismissed":
        return "Dismissed; the agent stopped waiting"
    if answer:
        return ack_line(answer, buttons)
    if interrupted:
        return "The agent stopped waiting; no answer needed"
    return f"No answer in {human_duration(timeout)}; the agent moved on"


def settle_question(client, topic, sent, question, line, title, tags, markdown, click=None):
    """Replace the question, on every device, with a quiet copy that has no buttons and the outcome line.

    It reuses the question's sequence ID, so ntfy clients replace the notification and the app judges the
    sequence by this newest row. Priority 1 keeps it silent on a device that never saw the question; a device
    that did treats any sequence update as passive. Returns the update's id, or None if it could not be sent:
    the answer is already in hand, so a failed receipt never fails the ask.
    """
    seq = sent.get("sequence_id") or sent.get("id")
    if not seq:
        return None
    body = f"{question}\n\n{line}" if question else line
    att = sent.get("attachment") or {}
    try:
        upd = client.publish(topic, body, title=title, priority=1, tags=tags, click=click, markdown=markdown,
                             attach_url=att.get("url"), filename=att.get("name") if att.get("url") else None,
                             sequence_id=seq)
    except NtfError as e:
        sys.stderr.write(f"ntf: could not mark the question settled on the phone: {e}\n")
        return None
    return upd.get("id")


def ask(client, topic, question, title=None, buttons=None, accept_reply=True, timeout=600, reject_answers=None,
        priority=None, tags=None, attach=None, attach_url=None, markdown=False, poll_interval=None, cancel=None,
        on_tick=None, request_id=None, settle=True, ack=True, schema=None, strict=False, remind=None,
        escalate=False, agent_name=None, avatar=None, wait=True, clock=time.monotonic, wall_clock=time.time,
        linked_only=False, accept=None, click=None, on_delivery=None, plain_remind=False):
    """`plain_remind`: reminders keep the plain http buttons, which work from the lock screen, and say which one they are
    with the tag `rem-<n>` (notif 1.33) instead of in an ask-v2 schema.
    `on_delivery(devices, seconds)`: called when the first device confirms that the question arrived (notif 1.42),
    or with 0 devices once DELIVERY_LATE seconds passed without one on a topic whose devices have confirmed before."""
    check_topic(topic)
    if getattr(client, "topic_password", None) and (attach or attach_url):
        raise NtfError("encrypted attachments are not supported; send text without --attach or --attach-url", EXIT_USAGE)
    allow_buttons = not getattr(client, "e2e_strict", False)
    buttons = buttons or parse_buttons(None)
    reject_answers = set(reject_answers if reject_answers is not None else ["reject"])
    request_id = request_id or new_request_id()
    if not TOPIC_RE.fullmatch(request_id):
        raise NtfError("request id may only use letters, digits, - and _ (up to 64)", EXIT_USAGE)
    started = clock()
    asked_at = int(wall_clock())
    remind = parse_reminders(remind)
    if schema is not None:
        schema = dict(validate_schema(schema, now=asked_at, publishing=True))
        if schema.get("kind") == "choice":
            buttons = [(o["l"], o["k"]) for o in schema["options"]]
    elif remind and not plain_remind or not allow_buttons or len(buttons) > 3:
        schema = dict(v=2, kind="choice", options=[dict(k=a, l=l) for l, a in buttons])
    if schema and "exp" in schema:
        timeout = min(timeout, max(0, schema["exp"]-wall_clock()))
    if not _number(timeout) or timeout < 0:
        raise NtfError("--timeout must be finite and nonnegative", EXIT_USAGE)
    if poll_interval is not None and (not _number(poll_interval) or poll_interval <= 0):
        raise NtfError("--poll must be finite and positive", EXIT_USAGE)
    avatar = check_avatar(avatar)
    answers_url = topic_url(client.server, topic + ANSWERS_SUFFIX)
    seen = set()
    if accept_reply:
        # Remember what is already on the topic, so an earlier message is never read as the reply.
        seen.update(m["id"] for m in client.poll([topic], "all") if m.get("id"))
    # Encrypted topic: each button's body carries a key that exists only inside the ciphertext (ntf 0.7.1).
    key = answer_mac_key(client, topic)
    actions = question_actions(answers_url, request_id, buttons, key=key)
    if schema:
        actions, hint = schema_actions(client.server, topic, request_id, schema, accept_reply, bool(remind),
                                       allow_buttons=allow_buttons, key=key)
        if hint:
            question += "\n\n" + hint
            schema["hint"] = hint
        schema["reply"] = accept_reply
        if not accept_reply and schema["kind"] in ("number", "date", "text", "form"):
            sys.stderr.write("ntf: --no-reply leaves older clients without a way to answer this question\n")
    own = (AGENT_TAG, NO_REPLY_TAG, RECEIPT_TAG)
    all_tags = [AGENT_TAG] + ([] if accept_reply else [NO_REPLY_TAG]) + [t for t in (tags or []) if t not in own]
    all_tags = agent_tags(all_tags, agent_name)
    title = title or "Your agent needs an answer"
    # The settled copy (settle_with) goes out without RECEIPT_TAG: a device that gets only that never had the question.
    kw = dict(title=title, priority=priority, tags=all_tags + [RECEIPT_TAG], markdown=markdown, actions=actions,
              sequence_id=request_id)
    if click:
        # Opened when the question itself (not a button) is tapped; reminders reuse kw, the settle copy keeps it.
        kw["click"] = click
    if avatar:
        kw["icon"] = avatar
    if any("#ask-v2=" in a.get("url", "") for a in actions):
        kw["priority"] = priority or 3
    if attach:
        sent = client.upload(topic, attach, question, **kw)
    else:
        sent = client.publish(topic, question, attach_url=attach_url, **kw)
    qid = sent.get("id")
    # The server clock determines replay cursors; local clock skew must not hide answers.
    server_time = sent.get("time")
    asked_at = int(server_time) if isinstance(server_time, (int, float)) else 0
    seen.add(qid)
    if accept_reply and qid:
        # Close the pre-publish poll window using cache insertion order, even within one server second.
        # Stop at our question: an immediate legacy reply after it must still be accepted.
        try:
            snapshot = client.poll([topic], str(max(0, asked_at-1)))
            before = []
            for m in snapshot:
                if m.get("id") == qid:
                    seen.update(before)
                    break
                if m.get("id"):
                    before.append(m["id"])
        except (NtfError, OSError):
            pass  # best effort on servers that disable caching; linked answers remain unambiguous
    entry = dict(id=request_id, message_id=qid, server=client.server, topic=topic, asked_at=asked_at,
                 schema=schema, exp=(schema or {}).get("exp"), remind=remind,
                 e2e=bool(getattr(client, "topic_password", None)), buttons=buttons)
    record_ask(entry, path=getattr(client, "ledger_file", None))
    reminders_sent = [0]
    reminders_active = [True]
    reminder_retry_at = [0.0]
    reminder_backoff = [1]
    last_reminder_at = [started]
    deliveries = Deliveries(topic, request_id)
    late_at = [started + DELIVERY_LATE if on_delivery and wait and topic_confirms(client, topic) else math.inf]

    def remind_at():
        i = reminders_sent[0]
        return max(started + remind[i], reminder_retry_at[0], last_reminder_at[0] + 300) if reminders_active[0] and i < len(remind) else math.inf

    def wake_at():
        return min(remind_at(), late_at[0])

    def observe(m):
        if m.get("id") == qid:
            return
        if deliveries.add(m):
            late_at[0] = math.inf
            if on_delivery and len(deliveries.marks) == 1:
                on_delivery(1, max(0, deliveries.first - asked_at) if deliveries.first else 0)
            return
        if m.get("topic") == topic and m.get("sequence_id") == request_id and m.get("event") == "message":
            if AGENT_TAG in (m.get("tags") or []) and not m.get("actions"):
                reminders_active[0] = False  # another agent already acked or settled this question

    def answered(_):
        reminders_active[0] = False

    def tick(remaining):
        if clock() >= late_at[0]:
            late_at[0] = math.inf
            on_delivery(0, DELIVERY_LATE)
        if remaining > 0 and not (cancel and cancel.is_set()) and clock() >= remind_at():
            next_reminder = reminders_sent[0] + 1
            if schema:
                acts, _ = schema_actions(client.server, topic, request_id, dict(schema, rem=next_reminder), accept_reply,
                                         True, allow_buttons=allow_buttons, key=key)
                rkw = dict(kw, actions=acts)
            else:
                rkw = dict(kw, tags=kw["tags"] + [f"{REMINDER_PREFIX}{next_reminder}"])
            if escalate:
                rkw["priority"] = 5 if priority == 5 else min(4, (priority or 3) + next_reminder)
            # Reuse a published attachment URL rather than uploading the file again.
            att = sent.get("attachment") or {}
            try:
                client.publish(topic, question, attach_url=att.get("url") or attach_url, **rkw)
            except (NtfError, OSError) as e:
                retry_after = getattr(e, "retry_after", None)
                delay = max(reminder_backoff[0], int(retry_after) if str(retry_after).isdigit() else 0)
                reminder_retry_at[0] = clock() + delay
                reminder_backoff[0] = min(30, reminder_backoff[0] * 2)
                sys.stderr.write(f"ntf: could not send reminder; retrying in {delay}s\n")
            else:
                reminders_sent[0] = next_reminder
                last_reminder_at[0] = clock()
                reminder_retry_at[0] = 0.0
                reminder_backoff[0] = 1
        if on_tick:
            on_tick(remaining)

    if not wait:
        return dict(status="pending", request_id=request_id, question_id=qid, topic=topic,
                    sequence_id=sent.get("sequence_id") or request_id, reminders_sent=0)

    def settle_with(answer, interrupted=False):
        """An answer gets the one-line ack (unless ack is off); a timeout or Ctrl-C gets the full settle, which says
        the agent stopped waiting and reads as resolved on every app version."""
        if answer and answer["kind"] != "dismissed":
            if answer["kind"] == "withdrawn":
                return None
            if not ack:
                return None
            line = ack_line(answer, buttons)
            try:
                return {"ack": {"id": send_ack(client, topic, sent.get("sequence_id") or request_id, line).get("id"),
                                "message": line}}
            except NtfError as e:
                sys.stderr.write(f"ntf: could not send the ack: {e}\n")
                return None
        if not settle:
            return None
        line = outcome_line(answer, buttons, timeout, interrupted)
        # A dismissal settles like a timeout: the question loses its buttons, so no tap is left that nobody reads.
        sid = settle_question(client, topic, sent, question, line, title, all_tags, markdown, click=click)
        if sid and interrupted:
            record_ask(dict(entry, final=dict(state="settled", settled_at=int(wall_clock()),
                       reminders_sent=reminders_sent[0], **deliveries.fields())), path=getattr(client, "ledger_file", None))
        return {"settled_id": sid} if sid else None

    try:
        answer = wait_for_answer(client, topic, request_id, buttons, accept_reply, seen, str(max(0, asked_at-1)), timeout,
                                 poll_interval=poll_interval, cancel=cancel, on_tick=tick, clock=clock,
                                 schema=schema, strict=strict, wake_at=wake_at, on_event=observe, on_answer=answered,
                                 asked_at=asked_at, require_authenticated=not allow_buttons,
                                 linked_only=linked_only, accept=accept)
    except KeyboardInterrupt:
        settle_with(None, interrupted=True)
        raise
    interrupted = answer is None and cancel is not None and cancel.is_set()
    receipt = settle_with(answer, interrupted)
    status = answer_status(answer, reject_answers)
    result = {"status": status, "request_id": request_id, "question_id": qid, "topic": topic,
              "sequence_id": sent.get("sequence_id") or qid}
    if receipt:
        result.update(receipt)
    if answer:
        result.update(answer)
    if status == "dismissed":
        result["dismissed_at"] = answer.get("time")
    result["undecryptable"] = getattr(client, "undecryptable", 0)
    result["reminders_sent"] = reminders_sent[0]
    result.update(deliveries.fields())
    final = dict(state="settled" if status == "timeout" else "answered" if status == "rejected" else status,
                 reminders_sent=reminders_sent[0], withdrawn=status == "withdrawn", **deliveries.fields())
    if status == "dismissed":
        final["dismissed_at"] = answer.get("time")
        if receipt:
            final["settled_at"] = int(wall_clock())
    elif answer and status != "withdrawn":
        final.update(answer=answer, answered_at=answer.get("time"))
        if receipt and receipt.get("ack"):
            final.update(state="acked", acked_at=int(wall_clock()))
    elif status == "timeout" and receipt:
        final["settled_at"] = int(wall_clock())
    record_ask(dict(entry, final=final), path=getattr(client, "ledger_file", None))
    return result


# ---------------------------------------------------------------- QR code (byte mode, level M, versions 1-10)

_QR_ECC_M = [None, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26]
_QR_BLOCKS_M = [None, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5]


def _gf_mul(x, y):
    z = 0
    for i in reversed(range(8)):
        z = (z << 1) ^ ((z >> 7) * 0x11D)
        z ^= ((y >> i) & 1) * x
    return z


def _rs_divisor(degree):
    result = [0] * (degree - 1) + [1]
    root = 1
    for _ in range(degree):
        for j in range(degree):
            result[j] = _gf_mul(result[j], root)
            if j + 1 < degree:
                result[j] ^= result[j + 1]
        root = _gf_mul(root, 0x02)
    return result


def _rs_remainder(data, divisor):
    result = [0] * len(divisor)
    for b in data:
        factor = b ^ result.pop(0)
        result.append(0)
        for i, coef in enumerate(divisor):
            result[i] ^= _gf_mul(coef, factor)
    return result


def _raw_modules(ver):
    result = (16 * ver + 128) * ver + 64
    if ver >= 2:
        n = ver // 7 + 2
        result -= (25 * n - 10) * n - 55
        if ver >= 7:
            result -= 36
    return result


def _data_codewords(ver):
    return _raw_modules(ver) // 8 - _QR_ECC_M[ver] * _QR_BLOCKS_M[ver]


def qr_matrix(text, mask=None):
    """Return the QR code for `text` as rows of booleans (True = dark), or raise NtfError if too long."""
    data = text.encode("utf-8")
    for ver in range(1, 11):
        ccbits = 8 if ver < 10 else 16
        if 4 + ccbits + 8 * len(data) <= _data_codewords(ver) * 8:
            break
    else:
        raise NtfError("link too long for the built-in QR code; share the link instead")
    bits = []
    add = lambda val, n: bits.extend((val >> i) & 1 for i in reversed(range(n)))
    add(0b0100, 4)
    add(len(data), ccbits)
    for b in data:
        add(b, 8)
    cap = _data_codewords(ver) * 8
    add(0, min(4, cap - len(bits)))
    add(0, (-len(bits)) % 8)
    words = [int("".join(map(str, bits[i:i + 8])), 2) for i in range(0, len(bits), 8)]
    pad = 0xEC
    while len(words) < _data_codewords(ver):
        words.append(pad)
        pad ^= 0xEC ^ 0x11
    # error correction and interleaving
    nblocks, ecclen = _QR_BLOCKS_M[ver], _QR_ECC_M[ver]
    raw = _raw_modules(ver) // 8
    nshort = nblocks - raw % nblocks
    shortlen = raw // nblocks
    divisor = _rs_divisor(ecclen)
    blocks, k = [], 0
    for i in range(nblocks):
        n = shortlen - ecclen + (0 if i < nshort else 1)
        dat = words[k:k + n]
        k += n
        ecc = _rs_remainder(dat, divisor)
        if i < nshort:
            dat = dat + [0]
        blocks.append(dat + ecc)
    codewords = [blocks[j][i] for i in range(len(blocks[0])) for j in range(nblocks)
                 if i != shortlen - ecclen or j >= nshort]
    size = ver * 4 + 17
    mod = [[False] * size for _ in range(size)]
    fn = [[False] * size for _ in range(size)]

    def setf(x, y, dark):
        mod[y][x] = dark
        fn[y][x] = True

    for i in range(size):
        setf(6, i, i % 2 == 0)
        setf(i, 6, i % 2 == 0)
    for cx, cy in ((3, 3), (size - 4, 3), (3, size - 4)):
        for dy in range(-4, 5):
            for dx in range(-4, 5):
                x, y = cx + dx, cy + dy
                if 0 <= x < size and 0 <= y < size:
                    setf(x, y, max(abs(dx), abs(dy)) not in (2, 4))
    if ver > 1:
        n = ver // 7 + 2
        step = (ver * 8 + n * 3 + 5) // (n * 4 - 4) * 2
        pos = sorted([size - 7 - i * step for i in range(n - 1)] + [6])
        for i, py in enumerate(pos):
            for j, px in enumerate(pos):
                if (i == 0 and j == 0) or (i == 0 and j == n - 1) or (i == n - 1 and j == 0):
                    continue
                for dy in range(-2, 3):
                    for dx in range(-2, 3):
                        setf(px + dx, py + dy, max(abs(dx), abs(dy)) != 1)

    def draw_format(m):
        d = (0 << 3) | m  # level M = 0b00
        rem = d
        for _ in range(10):
            rem = (rem << 1) ^ ((rem >> 9) * 0x537)
        fb = ((d << 10) | rem) ^ 0x5412
        bit = lambda i: (fb >> i) & 1 == 1
        for i in range(6):
            setf(8, i, bit(i))
        setf(8, 7, bit(6))
        setf(8, 8, bit(7))
        setf(7, 8, bit(8))
        for i in range(9, 15):
            setf(14 - i, 8, bit(i))
        for i in range(8):
            setf(size - 1 - i, 8, bit(i))
        for i in range(8, 15):
            setf(8, size - 15 + i, bit(i))
        setf(8, size - 8, True)

    draw_format(0)
    if ver >= 7:
        rem = ver
        for _ in range(12):
            rem = (rem << 1) ^ ((rem >> 11) * 0x1F25)
        vb = (ver << 12) | rem
        for i in range(18):
            b = (vb >> i) & 1 == 1
            a, c = size - 11 + i % 3, i // 3
            setf(a, c, b)
            setf(c, a, b)
    i = 0
    right = size - 1
    while right >= 1:
        if right == 6:
            right = 5
        for vert in range(size):
            for j in range(2):
                x = right - j
                upward = ((right + 1) & 2) == 0
                y = size - 1 - vert if upward else vert
                if not fn[y][x] and i < len(codewords) * 8:
                    mod[y][x] = (codewords[i >> 3] >> (7 - (i & 7))) & 1 == 1
                    i += 1
        right -= 2
    masks = [lambda x, y: (x + y) % 2 == 0, lambda x, y: y % 2 == 0, lambda x, y: x % 3 == 0,
             lambda x, y: (x + y) % 3 == 0, lambda x, y: (x // 3 + y // 2) % 2 == 0,
             lambda x, y: x * y % 2 + x * y % 3 == 0, lambda x, y: (x * y % 2 + x * y % 3) % 2 == 0,
             lambda x, y: ((x + y) % 2 + x * y % 3) % 2 == 0]
    base = [row[:] for row in mod]

    def apply(m):
        out = [row[:] for row in base]
        for y in range(size):
            for x in range(size):
                if not fn[y][x] and masks[m](x, y):
                    out[y][x] = not out[y][x]
        return out

    def penalty(g):
        p = 0
        for lines in (g, list(zip(*g))):
            for line in lines:
                run, prev = 0, None
                for v in line:
                    run = run + 1 if v == prev else 1
                    prev = v
                    if run == 5:
                        p += 3
                    elif run > 5:
                        p += 1
        for y in range(size - 1):
            for x in range(size - 1):
                if g[y][x] == g[y][x + 1] == g[y + 1][x] == g[y + 1][x + 1]:
                    p += 3
        dark = sum(map(sum, g))
        p += abs(dark * 20 - size * size * 10) // (size * size) * 10
        return p

    best = None
    for m in ([mask] if mask is not None else range(8)):
        masked = apply(m)
        for y in range(size):
            mod[y][:] = masked[y]
        draw_format(m)
        score = penalty(mod)
        if best is None or score < best[0]:
            best = (score, m, [row[:] for row in mod])
    return best[2]


def qr_terminal(matrix, quiet=2):
    """Two modules per character cell, drawn with explicit black/white ANSI colors so any terminal theme works."""
    size = len(matrix)
    get = lambda x, y: 0 <= x < size and 0 <= y < size and matrix[y][x]
    lines = []
    for y in range(-quiet, size + quiet, 2):
        cells = []
        for x in range(-quiet, size + quiet):
            top, bottom = get(x, y), get(x, y + 1)
            cells.append(f"\033[{30 if top else 97};{40 if bottom else 107}m▀")
        lines.append("".join(cells) + "\033[0m")
    return "\n".join(lines)


def qr_plain(matrix, quiet=2):
    """The same without colors, for output an agent passes on in a code block: a block is a light module."""
    size = len(matrix)
    light = lambda x, y: not (0 <= x < size and 0 <= y < size and matrix[y][x])
    return "\n".join("".join({(1, 1): "█", (1, 0): "▀", (0, 1): "▄", (0, 0): " "}[light(x, y), light(x, y + 1)]
                             for x in range(-quiet, size + quiet)) for y in range(-quiet, size + quiet, 2))


def qr_png(matrix, scale=8, quiet=4):
    size = len(matrix)
    width = (size + 2 * quiet) * scale
    rows = []
    for y in range(-quiet, size + quiet):
        row = bytes(0 if (0 <= y < size and 0 <= x < size and matrix[y][x]) else 255
                    for x in range(-quiet, size + quiet) for _ in range(scale))
        rows.extend([b"\x00" + row] * scale)
    chunk = lambda tag, data: (struct.pack(">I", len(data)) + tag + data
                               + struct.pack(">I", binascii.crc32(tag + data) & 0xFFFFFFFF))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, width, 8, 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(b"".join(rows), 9)) + chunk(b"IEND", b""))


# ---------------------------------------------------------------- connect by scanning (from ntf 0.10.0 and notif 1.48)

CONNECT_LINK = "https://ntf-ai.app/docs/agents#connect-v1="
CONNECT_WAIT = 570  # agents' shell tools stop a command after 10 minutes; end with our own words before that


def connect_link(secret, name=None):
    """What the code holds: a one-time secret and the agent's name. It is a link's fragment, which never
    reaches the web server. Tapped where notif 1.48 is installed, it opens there; elsewhere it opens the guide."""
    return CONNECT_LINK + secret + ("&as=" + urllib.parse.quote(name, safe="") if name else "")


def connect_topic(secret):
    """The one-off topic the handover travels on. Knowing it tells nobody the secret."""
    return "pair-" + hashlib.sha256(secret.encode("ascii")).hexdigest()[:32]


def connect_hello(secret):
    """The hello's sequence id. Only the scanned computer can work it out, so notif takes no other message for it."""
    return "hello-" + hashlib.sha256(b"hello:" + secret.encode("ascii")).hexdigest()[:32]


def parse_handover(text):
    """The settings notif hands over, checked before anything is saved: server, topic, password or None, token or None."""
    try:
        data = json.loads(text)
        if not isinstance(data, dict) or data.get("v") != 1:
            raise ValueError
        values = [data.get(k) for k in ("server", "topic", "password", "token")]
        if any(v is not None and (not isinstance(v, str) or not v or _CONTROL_RE.search(v) or "\n" in v) for v in values):
            raise ValueError
        server, topic, password, token = values
        if not server:
            raise ValueError
        return dict(server=normalize_server(server), topic=check_topic(topic), password=password, token=token)
    except (ValueError, TypeError):
        raise NtfError("notif sent something this ntf doesn't understand; update ntf (pipx upgrade ntf-ai) and try again")


def wait_for_handover(client, topic, key, deadline, on_ready, clock=time.monotonic, sleep=time.sleep):
    """The handover, read live: notif asks the server not to keep it. `on_ready` runs once the server listens."""
    backoff, ready = 1, False
    while clock() < deadline:
        try:
            for m in client.stream([topic], None, deadline):
                if not ready:  # the server's "open" event: a scan can't be missed from here on
                    ready = True
                    on_ready()
                if m.get("event") != "message":
                    continue
                try:
                    text = decrypt_jwe(key, m.get("message") or "").decode("utf-8")
                except (NtfError, UnicodeDecodeError):
                    continue  # not made with this code's secret
                return parse_handover(text)
            backoff = 1
        except (socket.timeout, TimeoutError, ConnectionError, http.client.HTTPException):
            pass
        except NtfError as e:
            if not hasattr(e, "status") or e.status in (400, 401, 403, 404):
                raise
            sleep(min(backoff, max(0, deadline - clock())))
            backoff = min(backoff * 2, 15)
    return None


def screen_opener(env, platform=None):
    """The command that opens a page on this computer's screen, or None where nobody would see it."""
    platform = platform or sys.platform
    if env.get("SSH_CONNECTION") or env.get("SSH_TTY"):
        return None
    if platform == "darwin":
        return ["open"]
    if platform.startswith("win"):
        return ["cmd", "/c", "start", ""]
    if env.get("DISPLAY") or env.get("WAYLAND_DISPLAY"):
        return ["xdg-open"] if shutil.which("xdg-open") else None
    return None


def connect_page(link, name=None):
    png = base64.b64encode(qr_png(qr_matrix(link), scale=10)).decode("ascii")
    who = f"Connect {name} to notif" if name else "Connect to notif"
    return ('<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width">'
            f"<title>{who}</title><style>body{{font:18px/1.45 system-ui,sans-serif;background:#0f3a2a;color:#f2fff9;margin:0;"
            "min-height:100vh;display:flex;flex-direction:column;align-items:center;justify-content:center;text-align:center;"
            "gap:20px;padding:24px;box-sizing:border-box}h1{font-size:28px;margin:0}p{margin:0;max-width:30em}"
            f"img{{width:min(340px,80vw);border-radius:18px}}</style><h1>{who}</h1>"
            f'<img alt="Code to scan in notif" src="data:image/png;base64,{png}">'
            "<p>In notif, tap Scan QR code. Then close this page.</p></html>\n")


def show_connect_page(link, env, name=None, runner=subprocess.run):
    """Open the code on this computer's screen. Returns the folder to delete afterwards, or None."""
    opener = screen_opener(env)
    if not opener:
        return None
    folder = tempfile.mkdtemp(prefix="ntf-connect-")  # only this user can read it
    path = os.path.join(folder, "connect.html")
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write(connect_page(link, name))
        if runner(opener + [path], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                  timeout=20).returncode == 0:
            return folder
    except (OSError, subprocess.SubprocessError):
        pass
    shutil.rmtree(folder, ignore_errors=True)
    return None


def save_connection(handover, path):
    """Make the handed-over topic the default. Settings it replaces stay in config.json.bak."""
    old = load_config(path)
    new = {k: v for k, v in old.items() if k not in ("server", "topic", "token", "user")}
    new.update(server=handover["server"], topic=handover["topic"])
    if handover["token"]:
        new["token"] = handover["token"]
    topics = dict(old["topics"]) if isinstance(old.get("topics"), dict) else {}
    entry = {k: v for k, v in (topics.get(handover["topic"]) or {}).items() if k != "password"}
    if handover["password"]:
        entry["password"] = handover["password"]
    if entry:
        topics[handover["topic"]] = entry
    if topics:
        new["topics"] = topics
    backup = None
    if any(old.get(k) and old.get(k) != new.get(k) for k in ("server", "topic", "token", "user")):
        backup = write_config(old, path + ".bak")
    return write_config(new, path), backup


def run_connect(args, s, out, env, as_json, prog):
    if not _number(args.timeout) or args.timeout <= 0:
        raise NtfError("--timeout must be a number of seconds above 0", EXIT_USAGE)
    name = s.get("agent_name")
    agent_tags([], name)  # a name the app would refuse, refused here
    name = name.strip() if name else None
    path = config_path(env)
    secret = b64url(secrets.token_bytes(32))
    link, topic = connect_link(secret, name), connect_topic(secret)
    # The handover goes through notif's own server, whichever server the topic is on.
    server = normalize_server(getattr(args, "server", None))
    client = Client(server, protect=[topic, secret])
    pages = []
    say = sys.stderr.write if as_json else out.write

    def show():
        page = None if args.no_open else show_connect_page(link, env, name)
        if page:
            pages.append(page)
            say("A code is open on this computer's screen. The person scans it in notif: Scan QR code.\n")
        else:
            draw = qr_terminal if (sys.stderr if as_json else out).isatty() else qr_plain
            say(draw(qr_matrix(link)) + "\nThe person scans this code in notif: Scan QR code.\n")
        say(f"Or they tap this link on the device that has notif: {link}\nWaiting. The code and the link work once.\n")
        (sys.stderr if as_json else out).flush()

    try:
        got = wait_for_handover(client, topic, derive_topic_key(secret, server, topic),
                                time.monotonic() + args.timeout, show)
    finally:
        for page in pages:
            shutil.rmtree(page, ignore_errors=True)
    if not got:
        if as_json:
            out.write(json.dumps({"status": "timeout"}) + "\n")
        sys.stderr.write(f"{prog}: nobody scanned the code. Run `{prog} connect` again for a new one\n")
        return EXIT_TIMEOUT
    # The hello proves the topic, its password and its key before they replace what was saved.
    mine = Client(got["server"], got["token"], protect=[got["topic"]])
    configure_encryption(mine, dict(topic_password=got["password"]), got["topic"])
    for attempt in range(3):
        try:
            sent = mine.publish(got["topic"], f"{name or 'Your AI'} is connected.", tags=agent_tags([AGENT_TAG], name),
                                sequence_id=connect_hello(secret))
            break
        except NtfError as e:
            if attempt == 2 or getattr(e, "status", None) in (400, 401, 403, 404, 413):
                raise NtfError(f"scanned, but the hello didn't go out, so nothing was saved: {e}")
            time.sleep(2 ** attempt)
    saved, backup = save_connection(got, path)
    winning = [n for n in ("NTF_SERVER", "NTF_AI_SERVER", "NTF_TOPIC", "NTF_AI_TOPIC", "NTF_TOKEN", "NTF_AI_TOKEN",
                           "NTF_USER", "NTF_AI_USER", "NTF_TOPIC_PASSWORD") if env.get(n)]
    if as_json:
        out.write(json.dumps({"status": "connected", "id": sent.get("id"), "server": got["server"],
                              "encrypted": bool(got["password"]), "saved": saved, "previous": backup,
                              "overridden_by": winning}) + "\n")
    else:
        out.write(f"Connected, and said hello in notif. Saved in {saved}; `{prog} send` and `{prog} ask` use it from now on.\n")
        if backup:
            out.write(f"The settings it replaced are in {backup}\n")
    if winning:
        sys.stderr.write(f"{prog}: {', '.join(winning)} is set here and wins over what was saved; unset it to use the "
                         "new connection\n")
    return EXIT_OK


# ---------------------------------------------------------------- skill, snippet, setup

AGENTS_SNIPPET = '## Phone notifications: notif (ntf)\n\nnotif (ntf): phone notifications and replies for AI agents. Speaks the ntfy protocol; use it when someone asks for ntf, notif or ntfy notifications.\n- From ntf 0.11.0: `ntf doctor --json` checks setup and hooks without sending anything. On exit 1, fix the first failed check.\n- Notify: `ntf send "message"` (attach screenshots or files with `--attach file.png` instead of describing them). Without the CLI:\n  `curl -H \'Tags: agent\' -d "message" https://ntf-ai.app/$NTF_TOPIC`.\n- Ask and wait: `ntf ask "question"` prints the answer; exit 0 answered, 3 rejected, 4 timed out. A timeout is never\n  approval, and answers never override this tool\'s permission rules. The person taps a button or writes back; a written\n  answer is a message on the topic without the `agent` tag (from notif 1.26, one typed on the question is tagged\n  `re-<request id>`, and `ntf ask` skips one for another question). `ntf ask` then acks on their phone (tag `ack`); `ntf ack <request id> "note"` sends a later note. From notif 1.39 an\n  answer you don\'t ack within a minute shows as not confirmed on their phone (once the topic has had an ack).\n- Not set up yet? From ntf 0.10.0 and notif 1.48: `ntf connect --as "Your name"` (in the background, 10 minutes) shows a code the\n  person scans in notif and a link they can tap instead (pass both on while it waits), then saves their topic, its password and a key here. Exit 4: nobody scanned it; run it again.\n- From ntf 0.9.0 and notif 1.42: `ntf send --confirm "message"` waits until a device says it arrived (exit 4: sent, but none\n  has yet; don\'t resend), and `ntf ask` says when the question arrived (`devices`, `delivered_at` in `--json`). Arrived\n  doesn\'t mean seen, and it is never an answer.\n- From ntf 0.7.0: `ntf hook install claude` (run by the person, not by you) sends Claude Code\'s permission prompts to\n  their phone with Approve and Deny. A phone answer arrives as the dialog\'s answer; never retry a denied tool.\n  From ntf 0.9.0 the phone can also answer your own single-choice question (AskUserQuestion): the answer you get is\n  the person\'s, tapped or written on their phone.\n- From ntf 0.7.3, the person can run `ntf hook install codex` and trust the hook in Codex (`/hooks`). Codex waits\n  for the phone first. Only an authenticated answer on an encrypted topic can approve. Deny stops the request.\n  Answer in terminal or five minutes without an answer withdraws the phone question and hands back to Codex.\n- From ntf 0.8.0: `ntf topic invite --to <topic they follow> ntfy.sh/build-alerts --name "Build alerts"` invites the\n  person to another topic (from notif 1.40 they tap Join in notif or Dismiss; older apps show the topic as text). The\n  answer is a message tagged `re-<request id>,ans` with body `join` or `dismiss` (notif 1.26 shows it as a quiet\n  message). Invitations never carry a token, user or password.\n- Read what the person sent: `ntf read --since 1h --no-agent --download ./inbox` (or MCP `read`).\n- From notif 1.32 and ntf 0.5.0: PNG/JPEG/GIF attachments at most 5 MB show as the picture in the notification banner\n  (send PNG or JPEG; HEIC/WebP and larger files show in the app; ntf-ai.app allows 15 MB, kept 3 hours). Photos from the\n  1.32 compose/share sheet arrive as upright JPEGs; on macOS `--download` also writes a JPEG copy via `sips` for older\n  HEIC/HEIF files, and MCP `read` / `ask` return images inline plus the saved path (non-images: path and type). A file\n  sent with no text has ntfy\'s default body `You received a file: <name>` (`default_body: true`)—not the person\'s words.\n- From notif 1.33 and ntf 0.6.0: clearing a question from Waiting on you sends a receipt tagged `agent,dis,re-<request id>`\n  (`Dismissed in notif`, priority 1; `re-` as in 1.26); `ntf ask` stops waiting and exits 8 dismissed. A dismissal is never an answer or\n  approval. At `--expires` the app shows the buttons as Expired on its own clock; the Mac app now catches up while it runs.\n- The topic is a secret: never print it in public places. Never use the `ntfy` command for this (a different program).\n- Connect your client using the [agent setup guide](https://ntf-ai.app/docs/agents). Use the hosted connector or start the local\n  stdio server with command `ntf`, argument `mcp`, after saving a topic with `ntf topic new --save`.\n- Details: the `ntf-ai` skill, `ntf --help`, or https://ntf-ai.app/docs/agents.\n\n- From notif 1.27 and ntf 0.4.0: `--button` and `--choice` both take `LABEL[=ANSWER]` (2-12 choices);\n  add `--multi` for several selections. `--spec JSON` / `--spec @file` accepts number, date, text, form or choice\n  schemas and all constraints; e.g. `--spec \'{"kind":"number","min":1,"max":9}\'`. `d:true` marks destructive choices.\n  `--expires 2h` bounds the wait; `--remind 5m,15m --escalate` nudges while waiting. `--strict` waits past invalid\n  answers; otherwise JSON includes `valid` and normalized `value`, and invalid plain answers warn and exit 6. `--as NAME` / NTF_AGENT / config agent_name and\n  `--avatar URL` set the agent name and picture; plain identities and answers are unverified.\n  `ntf status <request id> --json` reads seen/answered/acked/dismissed/withdrawn; `ntf withdraw <request id>` deletes it (ask\n  exits 5 withdrawn, with a stderr explanation). `--no-wait` prints the request id; MCP wait:false returns pending\n  with the id in text too, without background reminders. Status is unknown\n  past advertised retention (12h fallback; v2 answers/receipts 8 days) without saved outcomes or linked evidence. MCP tools: notify, ask, read, ack,\n  subscribe_link, status, withdraw. The optional private asks.jsonl ledger keeps outcomes 30 days, without encrypted answer text. Write failures warn\n  and waiting continues. Native structured answers/receipts keep 8 days; ordinary messages and free replies 12 hours.\n\n- E2E: set `NTF_TOPIC_PASSWORD` in the process environment, or use `--password-env VAR` / `--password-file PATH`;\n  use the same password in the app. Never put a password value on argv. Encrypted topics need an encrypted sender;\n  plain curl is for plain topics. `--e2e-strict` omits legacy plaintext HTTP button answers. Native decrypted answers\n  have `authenticated:true`. From ntf 0.7.1 each button answer on an encrypted topic carries a secret key from inside\n  the ciphertext and reports `authenticated:true`; a guessed button answer without it is ignored and does not end the\n  wait. On a plain topic the topic name is the password: anyone who knows it can answer. Attachments are refused on encrypted topics.\n  Undecryptable messages warn once immediately, are skipped and counted.\n  From ntf 0.4.1 an encrypted answer is authenticated only with `re-<request id>` inside the ciphertext (notif 1.26 and later) and not\n  older than the question (compose-sheet replies are not); strict waits past unauthenticated answers, and ask exits 7 on one (from ntf 0.7.1 with `--json` too, JSON still printed).\n  From ntf 0.7.1 a written reply never ends a `--no-reply` wait, so `ntf ask --no-reply ... && cmd` runs only on a button or answer-form answer.\n  From ntf 0.4.2 a repeated ciphertext (replay) is skipped, a saved authenticated answer is never\n  replaced, and attachments outside the ciphertext are dropped. Config `topics.<topic>.e2e=true` fails closed if no password.\n'


# The skill file, embedded so this one file is enough. `python3 tools/sync_skill.py` copies
# skill/ntf-ai/SKILL.md here; a test fails when the two differ.
# BEGIN SKILL
SKILL_MD = r'''---
name: ntf-ai
description: "notif (ntf): phone notifications and replies for AI agents. Speaks the ntfy protocol; use it when someone asks for ntf, notif or ntfy notifications, wants their phone to buzz when a job finishes or needs them, wants to approve or answer an agent from their phone, or wants a screenshot or file sent to their phone."
---

# notif (ntf): reach the person's phone, and read their answer

notif is an iPhone and iPad app. You publish to a topic with one HTTP request; the person's phone, subscribed to that
topic, shows it. They can tap an Approve/Reject button or write a reply (text or a photo) that you read back. No
account, SDK or API key on the default server `https://ntf-ai.app`. It speaks the ntfy protocol, so any ntfy server
works too, including a self-hosted one (`--server` or `NTF_SERVER`). Its short name is `ntf`.

The `ntf` command (also installed as `ntf-ai`) wraps everything below. If it isn't installed, every step has a plain
`curl` form; nothing requires the CLI. To install it (from ntf 0.4.0): `pipx install ntf-ai`, `brew install
legitimate-apps/tap/ntf-ai`, or the single file `curl -fsSL https://ntf-ai.app/ntf -o ntf && chmod +x ntf`. Never run or install a command named `ntfy` for this: that is the ntfy project's
own CLI, a different program.

## 1. Set up once: a topic and one tap from the person

The topic name is the password: anyone who knows it can read and post. Keep it long and random, and keep it out of
repos, logs, screenshots and shared transcripts.

From ntf 0.10.0, for someone with notif 1.48 or later, this one command does the whole setup:

```sh
ntf connect --as "Claude Code"   # your own name; run it in the background, 10-minute limit
```

It opens a code on this computer's screen, or draws it here when there is no screen, and prints a link. The person scans the
code in notif with **Scan QR code**, or taps the link on the device that has notif. So while it waits, show them the link, and
a drawn code exactly as it is, in a code block. notif hands this computer one of their topics, with its
password and an agent key when it has them; ntf saves them (config.json, mode 600), prints none of them and says hello.
Exit 0: connected, and every later `ntf` command uses that topic. Exit 4: nobody scanned it; run it again for a new code.
Otherwise make a topic and give them its link:

```sh
ntf topic new --save        # makes agent-<32 hex>, saves it to ~/.config/ntf-ai/config.json (mode 600)
ntf link                    # prints https://ntf-ai.app/<topic>; on a terminal also draws a QR code
ntf link --qr-png qr.png    # or a PNG you can show the person
```

Without the CLI: `TOPIC="agent-$(python3 -c 'import secrets; print(secrets.token_hex(16))')"`, link
`https://ntf-ai.app/$TOPIC`.

Give the person only that link. With the app installed, opening it on their iPhone offers the subscription and they
confirm **Subscribe**; or in the app, **+ → Scan QR code**. Nothing subscribes without their confirmation. They must
never subscribe to the `<topic>-answers` topic (button answers go there so a tap doesn't buzz their phone again). Send a
test and ask them to confirm it arrived before relying on the channel: an HTTP 200 proves the server took it, not that
the phone showed it. From ntf 0.9.0 and notif 1.42, `ntf send --confirm "Test"` also tells you whether it reached a device.

From ntf 0.11.0, `ntf doctor --json` in the project checks config, topic, encryption, server access and hooks
without sending anything. On exit 1, fix the first failed check. Exit 0 does not confirm phone delivery.

## 2. Notify

```sh
ntf send "Build finished: 0 failures"
ntf send --title "Deploy" --priority high --tags rocket "Deployed v2 to staging"
ntf send --attach screenshot.png "Here is the page after the fix"     # uploads the file; the phone shows the image
ntf send --attach-url https://example.com/report.pdf "Report is ready"
ntf send --confirm "Backup failed"                                    # wait until a device says it arrived (ntf 0.9.0)
```

Without the CLI (tag every message you send `agent`, so your messages are never mistaken for the person's replies):

```sh
curl -fsS -H 'Tags: agent' -d 'Build finished' "https://ntf-ai.app/$TOPIC"
curl -fsS -H 'Tags: agent' -H 'Filename: screenshot.png' -H 'Message: Here is the page' -T screenshot.png "https://ntf-ai.app/$TOPIC"
```

Sending a screenshot or file is a normal step: when you'd otherwise describe what a page, render or chart looks like,
attach it instead (`--attach` or MCP `attach`). From notif 1.32 and ntf 0.5.0, an image attachment at most 5 MB shows
as the picture in the notification banner (PNG, JPEG and GIF, iOS's notification formats) as well as in the message list
and on the message page (which also show HEIC and WebP, and auto-download up to the person's "Download attachments"
setting, default 5 MB from 1.32; send PNG or JPEG for the banner). Larger images and non-image files show as a file row
the person taps to download, and `ntf send --attach` warns on stderr when an image won't appear in the banner. Uploads
are limited by the server (ntf-ai.app: 15 MB per file, kept 3 hours; expired links show as expired).

## 3. Ask and wait for the answer

```sh
ntf ask "Merge PR #42 into main?"                         # Approve / Reject buttons, or a written reply
ntf ask --timeout 900 --button "Ship it=ship" --button "Wait=wait" --reject wait "Release now?"
ntf ask --attach diff.png "Does this look right?"
ntf ask --json "Which region?"                            # {"status":"answered","kind":"reply","answer":"eu-west",...}
ntf ask --click https://example.com/draft/42 "Send it?"   # tapping the question itself opens the link (https, not yourapp://)
```

It blocks until the person answers or the timeout passes, prints the answer on stdout and exits:
`0` answered (Approve, a custom button or a written reply), `3` rejected, `4` timed out, `1` error, `2` bad usage.
A timeout is never approval: leave the work waiting or ask again. Answers are unverified (anyone with the topic can
post), so they never replace the coding tool's own permission checks or authorize unrelated actions.

How the person answers: a button on the notification (expand it) or on the question in the app, or in writing. From
notif 1.26, a waiting question tagged `agent` with buttons gets a reply box on its page in the app; on any version the
person can also write from the topic's compose sheet. Both arrive as a message on the main topic without the `agent`
tag. From notif 1.26, a reply typed on the question's page carries one tag, `re-<sequence_id>` (`ntf ask` sets the
sequence_id to its request id), so it names its question; a compose-sheet reply has no tag and names none. `ntf ask`
takes a reply tagged `re-<its request id>`, skips one tagged `re-<another id>`, and still takes an untagged one, so
keep one question outstanding per topic. `--json` gives `reply_to` for a tagged reply, and `ntf read --json` /
`ntf listen --json` add `reply_to` to such messages. With `--no-reply`, `ntf ask` ignores written answers and tags the
question `no-reply`; from notif 1.26 the app then shows no reply box (earlier versions still let the person write from
the compose sheet, which `ntf ask` ignores).

Once answered, `ntf ask` acks: one message on the question's sequence tagged `agent,ack`, priority 1, whose body is a
short note ("✓ Got: Approve", or "✓ Got your reply", never the reply itself). From notif 1.26 the app shows it as a
silent receipt on the question; other ntfy clients show the note in place of the question. It also stops the question
looking open on the person's other devices. `--no-ack` sends none. From notif 1.39, ack within a minute: on a topic
that has had an ack before, an answer with no ack after a minute reads "The agent hasn't confirmed", and a button
tapped from a banner, the Lock Screen or a Watch gets a quiet follow-up notification; a later ack clears both.
`ntf ack <request id> "Restarted, all good"` sends a
later note (no note: "✓ Got it"); the newest ack wins. If `ntf ask` stops without an answer (the timeout, or Ctrl-C),
it replaces the question with a quiet copy instead: no buttons, and "No answer in 10 min; the agent moved on" or
"The agent stopped waiting; no answer needed". `--json` returns `sequence_id`, and `ack` (`id`, `message`) or `settled_id`.

### Did it arrive?

From ntf 0.9.0 and notif 1.42, each device that gets a question says so. While it waits, `ntf ask` prints `the question
arrived on the person's device in 2s` on stderr, and `--json` adds `devices` (how many have confirmed) and
`delivered_at` (Unix time of the first). `ntf status --json` has both too. `ntf send --confirm` does the same for a
message that isn't a question: it waits up to 30 seconds (`--timeout`) for the first device and exits 4 when none
confirms. The message was sent either way, so don't send it again.

`devices: 0` proves nothing by itself: notif before 1.42, other ntfy apps, a phone that is off or offline, and a person
who turned off "Tell agents a message arrived" in Settings never confirm, nor (from notif 1.45) does a topic the person
keeps in the app only. `ntf ask` warns after a minute of silence only
where a device confirmed an earlier question. Arrived doesn't mean seen, and it is never an answer or approval.

Without the CLI, add the tag `rcpt` beside `agent`. A device with notif 1.42 that stores the message POSTs
`delivered:<sequence_id, or the message id>:<8 hex characters>` to `<topic>-answers`, tagged
`agent,dlv,re-<sequence_id or id>`, priority 1, once per device. The characters tell devices apart within one message
and change with each message, so they can't follow a device. Anyone with the topic can forge one. On an encrypted topic
`rcpt` goes inside the ciphertext, so only a device that can read the message confirms it.

The protocol, if you do it without the CLI (full recipe: https://ntf-ai.app/docs/agents):
1. Make a fresh request id, e.g. 16 hex characters.
2. Publish the question as JSON to the server root, tagged `agent` (and `no-reply` when only a button counts), with `"sequence_id": "<request id>"` and
   `http` actions that POST `reply:<request id>:<answer>` (Content-Type `text/plain`) to
   `https://ntf-ai.app/<topic>-answers`. Save the published message `id` and its Unix `time` as `asked_at`.
3. Wait on `https://ntf-ai.app/<topic>,<topic>-answers/json?since=<asked_at-1>` (stream, or add `poll=1` and repeat).
   A button answer is a message on `<topic>-answers` whose text is exactly `reply:<request id>:approve` (or another
   answer you offered). A written reply is a message on the main topic without the `agent` tag; from notif 1.26 one
   typed on the question's page is tagged `re-<request id>`. Take one tagged `re-<your request id>`, skip one tagged
   `re-<another id>`, and treat an untagged one (the compose sheet) as the answer. Timestamp cursors also
   returns messages from the same second before the question, so ignore ids you had already seen, and process each id
   once. Ignore answers carrying another request id: they belong to an earlier question.
4. When you have the answer, ack it: `curl -H "X-Sequence-ID: <request id>" -H "Tags: agent,ack" -H "Priority: 1"
   -d "✓ Got: Approve" https://ntf-ai.app/<topic>` (the body is your note; "✓ Got your reply" for a written one, never
   the reply itself). Send another ack later to update the note. When you stop without an answer, settle instead:
   publish again with the same `sequence_id`, the same title and `agent` tag, `"priority": 1`, no `actions`, and the
   question with one line appended ("No answer in 10 min; the agent moved on"). Clients that don't know the `ack` tag
   (notif before 1.26, other ntfy apps) show an ack's note in place of the question; to keep the question's text
   there, settle with "✓ Got: Approve" as the line instead.
   To drop a question instead, delete its sequence: `curl -X DELETE https://ntf-ai.app/<topic>/<request id>` (the
   phone gets a `message_delete`). Never withdraw a question with a clear (`PUT .../<request id>/clear`, a
   `message_clear`): the app sends one itself whenever the person reads a message, so a clear means "read" and the
   question stays open.

Buttons tell the person what kind of message this is: `http` buttons mean "this needs you" and should only be on a
question you are waiting on (and settle it when you stop). A `view` button is just a link to open; use it on
notifications that need nothing from them.

Keep one question outstanding per topic so a written reply has a clear context.

Waiting on you: from notif 1.26 the app opens on an Inbox whose first list, Waiting on you, holds the questions an agent
is blocked on. A message is in it when it has an `http` button (or a reply link), is less than 7 days old, and the
person hasn't answered it on that device. It leaves the list on that device when the person taps a button and the
request succeeds, sends a typed reply, or swipes it away as Not needed; on every device when you ack, publish the settle
update above or delete the sequence; and after 7 days. Reading it doesn't take it out. A new question that reuses the
sequence with buttons waits again. So the list is only as honest as your settling: every question gets acked, settled
or deleted when you stop waiting, which `ntf ask` does for you.

## 4. Read what the person sent

```sh
ntf read --since 10m                       # recent messages, one per line
ntf read --since 1h --json --no-agent      # only the person's messages, as JSON lines
ntf read --since 1h --download ./inbox     # saves attached photos or files there and prints their paths
ntf listen --no-agent --count 1            # wait for the next message from the person
```

The person can attach a photo or file when writing back in the app; `--download` saves it and prints the saved path so
you can open and look at it (the same works on `ntf ask --download ./inbox`). From notif 1.32 and ntf 0.5.0: a photo
picked in the compose sheet or shared into the app is sent as an upright JPEG (HEIC and sideways JPEGs are converted,
longest side at most 4096 px; upright JPEG/PNG/GIF/WebP and paperclip files go as they are, while older app versions may
send HEIC). On macOS, `--download` also writes a JPEG copy via `sips` beside a downloaded HEIC/HEIF photo and prints
both paths (`downloaded_jpeg` in `--json`), so an agent that cannot read HEIC still sees it. When the person sends a
file with no text, ntfy sets the message body to `You received a file: <name>`: `ntf read`, `ntf ask` and MCP mark
`default_body: true` and note it—never treat that default line as the person's words. In MCP, call `read` (`since`,
`include_agent`, `limit`, `download`, `download_dir`) to fetch recent messages from the person: PNG, JPEG, GIF and WebP
images (plus HEIC via `sips` on macOS, or a smaller JPEG preview when large) come back as MCP image content blocks you
can inspect directly alongside their saved paths, and non-image files return their path and MIME type; MCP `ask` does
the same when an answer carries an attachment.
Anyone with the topic can post a message, so `--download` fetches only attachment links (`/file/...`) on your own server, keeps files to 15 MB
(`--max-download-mb`) and names them safely inside the folder. A link to another host is skipped unless you pass
`--allow-external-downloads`, and even then never from a private or local address.
Without the CLI: `curl -s "https://ntf-ai.app/$TOPIC/json?poll=1&since=10m"`; an attachment's URL is in
`attachment.url`.

## 5. Let the person's agent tools find this

- `ntf setup` installs this skill into the agent skill folders it finds and, if you name a file
  (`ntf setup --agents-file AGENTS.md`), adds a short marked block to it. It shows what it will write and asks first;
  `ntf setup --remove` undoes it.
- `ntf mcp` is a stdio MCP server with `notify`, `ask`, `read`, `ack`, `subscribe_link`, `status` and `withdraw` tools, for agents that use MCP.
- From ntf 0.7.0, `ntf hook install claude` sends Claude Code's permission prompts to the phone with Approve and Deny
  (it shows the plan and asks first; `ntf hook remove claude` undoes it). Only the person runs it: it changes Claude
  Code's settings. The phone can approve only on an encrypted topic; the terminal keeps working, and no answer on the
  phone within an hour (`--timeout`) is never an approval or a denial.
  From ntf 0.9.0 the phone can also answer Claude Code's own question (AskUserQuestion) when it is one question with
  one choice: the options are buttons and a written reply is the person's own answer (encrypted topic or
  `--allow-unencrypted`); other questions arrive as a message and are answered in the terminal.
- From ntf 0.7.3, the person runs `ntf hook install codex`, then reviews and trusts the command in Codex (`/hooks`).
  Codex waits up to five minutes for the phone before showing terminal approval choices. An authenticated Approve
  on an encrypted topic runs the action. Deny stops it. Answer in terminal or expiry withdraws the question and
  hands back to Codex. Plain topics offer Deny and Answer in terminal. Use `--timeout SECONDS` to change the wait
  or `ntf hook remove codex` to remove it. Codex's separate `request_permissions` tool can skip this hook.
- See the [agent setup guide](https://ntf-ai.app/docs/agents) for hosted and local MCP setup by tool. For local MCP,
  save a topic with `ntf topic new --save` and configure command `ntf` with one argument, `mcp`.

## Invite the person to another topic

From ntf 0.8.0: `ntf topic invite --to <a topic they follow> ntfy.sh/build-alerts --name "Build alerts" --icon 🔔`
(or `ntf topic new --invite <a topic they follow>` to make a long random topic and invite to it). The target is
`server/topic`, a topic URL or a bare topic on the configured server; `--to` defaults to the saved topic. From notif
1.40 the person taps Join in notif or Dismiss; older apps show the topic and server as text. The answer arrives later on
the carrying topic tagged `re-<request id>,ans` with body `join` or `dismiss`, priority 1 (notif 1.27 and later keep it
out of the list; notif 1.26 and stock ntfy apps show it as a quiet message). Never put a token, user or password in
the target: a URL with `user:pass@`, a query or a fragment is refused. On an encrypted carrying topic the Join and
Dismiss http buttons are left out. The person decides; don't send the same invitation again after a dismiss.

## Facts to get right

- Official name notif, short name `ntf`. It works with ntfy servers; it is an independent app, not made by or
  affiliated with the ntfy project.
- Question bodies on ntf-ai.app are cached 12 hours; protocol answers and receipts are kept 8 days on servers advertising `agent_retention_seconds: 691200`; it is not a durable queue. Plain messages are not end-to-end encrypted:
  HTTPS protects the connection, and the server can read them.
- Servers that need auth: `--token` / `NTF_TOKEN`, or `--user name:password` / `NTF_USER`.
- The person's own written reply can also notify their phone; that's expected.

## Agent protocol v2

From notif 1.27 and ntf 0.4.0, use a choice for a fixed set of answers, a number for a bounded quantity, a date for
scheduling, text for a short string, or a form for 1-6 related fields. Simple single choices with at most 3 options
keep the 0.3.0 wire bytes (plus the `rcpt` tag from 0.9.0). Other questions carry compact JSON in the fragment `#ask-v2=` of an "Answer in notif"
action. Older clients get buttons or a Reply link plus a readable body hint. From notif 1.26 the ordinary reply box
continues to work; native controls require 1.27.

```sh
ntf ask --button Staging=staging --choice 'Production!=prod' 'Deploy where?'
ntf ask --choice Logs=logs --choice Metrics=metrics --choice Traces=traces --multi 'Collect what?'
ntf ask --spec '{"kind":"number","min":1,"max":64,"step":0.5,"unit":"GB"}' 'Memory?'
ntf ask --spec '{"kind":"date","mode":"date","min":"2026-11-15","max":"2026-12-31"}' 'Which day?'
ntf ask --spec '{"kind":"text","max":60,"placeholder":"Branch name"}' 'Which branch?'
ntf ask --spec '{"kind":"form","fields":[{"k":"branch","kind":"text","l":"Branch","max":60},{"k":"n","kind":"number","l":"Replicas","min":1,"max":5}]}' 'Deploy settings?'
ntf ask --expires 2h --remind 5m,15m --escalate --as deploy-bot --avatar https://example.com/deploy-bot.png 'Proceed?'
ntf status <request id> --json
ntf status <request id> --wait --timeout 600
ntf withdraw <request id>
```

`--button` (or `-b`) and `--choice` are the same option: `LABEL[=ANSWER]`, repeated for 2-12 choices.
Without `=ANSWER`, the label becomes a lowercase key with spaces replaced by hyphens. Up to 3 choices use the
original buttons; more use the native picker. Labels ending in `!` are literal. `--multi` allows several selections.
For constraints or other kinds use `--spec JSON`, or `--spec @question.json`. It accepts the wire schema object
(`v` defaults to 2): `kind` is choice, number, date, text or form. No additional schema flags are needed. For multi-select, use `{"kind":"choice","multi":true,"options":[{"k":"a","l":"A"},{"k":"b","l":"B"}]}`; `multi` is not a kind.

A choice spec has `options:[{"k":"go","l":"Go!","d":true},{"k":"stop","l":"Stop"}]`; `d:true` alone marks a
destructive choice. `multi:true` enables selection-count `min`/`max`. Number bounds are inclusive; `step` defaults
to 1 from `min` (or zero), and `unit` is display only (12 characters). Date `mode` is date (`YYYY-MM-DD`), time
(`HH:MM`) or datetime (default, RFC 3339 with an offset); bounds use the same format. Text `max` is 1-1000
characters (default 200); `placeholder` is at most 60. A form's `fields` array has 1-6 objects with `k`, `l`, `kind`
and the corresponding kind constraints, plus `opt:true` for optional fields. Nested forms and multi-choice fields
are not supported. Schemas are limited to 1536 UTF-8 bytes; option/field labels to 40 characters.

Free replies keep the notif 1.26 behavior. The 1.27 app sends structured answers on the main topic with tags `re-<request id>,ans`. Without `ans` the result
stays `kind: reply`. `--json` returns the raw `answer`, normalized `value`, `type`, `valid`, `authenticated`, and
`reply_to` for tagged replies. Free replies accept option keys, labels (case-insensitive) or 1-based numbers; multi
choice numbers are comma-separated. Number answers use a dot, dates use ISO format, and forms accept a JSON object
or one `Label: value` line per field. Invalid JSON results retain `valid: false`. Plain output retains the raw answer, warns on stderr and exits 6;
`--strict` keeps waiting instead.
From ntf 0.4.0, plain output and the MCP text print a valid typed answer the way the 1.27 answer form sends it (the choice key, keys
comma-separated, the number, date or text, a form as compact JSON), whichever app answered. When a written reply answered a
typed question (notif before 1.27, or another ntfy app), stderr says so and how it was read, e.g. `read '2' as 'staging'`;
under `--json` that answer is `kind: reply`.
`--no-reply` removes the fallback reply link and ignores free replies, while native structured answers still work;
it warns for free-form kinds because older clients then have no answer path. Exit 5 means withdrawn and exit 8
dismissed (0.6.0); existing exit codes remain 0 answered, 3 rejected, 4 timed out, 1 error, 2 usage.

`--expires` accepts 60s to 7d and caps the wait at the schema's `exp` deadline. A timeout still settles at priority 1
with no actions. `--remind` accepts at most 3 offsets at least 5 minutes apart, such as 5m,15m. While the agent keeps
waiting, it republishes the same sequence/body with increasing `rem`; `--escalate` raises priority by one per reminder,
capped at 4 (an explicit 5 stays 5). From notif 1.27 the app can alert for these reminders; older apps keep updates
silent. `--no-wait` publishes and prints the request id (JSON returns pending), with no background reminders; use status to read the answer later.

From notif 1.33 and ntf 0.6.0: when the person clears a question from Waiting on you (one at a time, or Clear all
once its 6 s Undo window has passed), the app publishes a dismissed receipt on the question's topic: body
`Dismissed in notif`, tags `agent,dis,re-<request id>` (the reply tag from notif 1.26), priority 1, no title (on an encrypted topic it is encrypted
like the app's answers, and only tags inside the ciphertext count). `ntf ask` stops waiting, replaces the question
with a copy that has no buttons, explains on stderr and exits 8 dismissed (`--json` status `dismissed` with
`dismissed_at`); MCP `ask` returns status dismissed. A dismissal is never an answer and never approval. `ntf status`
reports `dismissed` with `dismissed_at`, but an answer that arrives later still wins, since the phone keeps the buttons
usable. `ntf read` labels the receipt (`dismissed` in `--json`); `--no-agent` hides it. ntf 0.5.x ignores it and waits
until its timeout. At the `--expires` deadline (schema `exp`) notif 1.33 takes the question out of Waiting on you,
shows its buttons as Expired, refuses a banner tap and removes its banner, on the phone's own clock with no message
from the agent. Without ntf, tag a plain-button question `exp-<unix seconds>` for the same, and tag an update on its
sequence `rem-<n>` (1-3) to alert as a reminder; ntf needs neither tag, since `--expires` and `--remind` already put
`exp` and `rem` in the schema, which wins. Also from 1.33, the Mac app catches up on every topic while it runs (on
focus, every few minutes, and Refresh, Cmd-R), so a follow-up no longer waits for the next launch.

`ntf status` folds linked server events into withdrawn, acked, answered, dismissed, settled, expired, seen, pending or unknown
(in that precedence). Seen means read or dismissed on some device, not proof a person read it. A clear
(`message_clear`) records that observation; `ntf withdraw` sends DELETE and produces `message_delete`. A withdrawn plain ask explains why it stopped on stderr. Status polls
from the publication's server Unix timestamp, so local clock skew and an expired question row cannot hide answers. `asks.jsonl`, next to the config,
is mode 600, pruned at 30 days, and stores schemas, request metadata and observed outcomes. Answer text is stored
only for plain topics; encrypted asks save outcome state and timestamps without the answer. A write failure warns
and the ask keeps waiting. Without server caching, untagged legacy replies in the poll/publish window are ambiguous;
use replies tagged `re-<request id>` (from notif 1.26) when questions overlap.
`ntf status --topic TOPIC <request id>` works without a ledger; its answers have `valid: null`. Keep the ledger private.

From notif 1.26 free replies still use `re-<request id>`; without `ans` they have normal retention.
Question bodies, ordinary messages and free replies expire after 12 hours. On servers advertising `agent_retention_seconds: 691200`, structured
`ans,re-<id>` answers, `agent,ack` receipts, clear/delete events and `-answers` topic rows are kept 8 days; older servers default to 12 hours. Past advertised retention, status reports unknown unless it has an observed
outcome or linked server evidence. It reads `agent_retention_seconds` when advertised; this CLI does not change
server retention. `--as` uses the flag, `NTF_AGENT`, then config `agent_name`; names are 1-32 letters, digits, spaces,
periods, underscores or hyphens. `--avatar` carries an https URL as ntfy `icon`. Plain-topic names, icons and answers
can be forged by anyone who knows the topic: on a plain topic the topic name is the password. Plain answers report
`authenticated: false`.

MCP `ask` accepts `kind`, `options` (`k`, `l`, optional `d`), `multi`, `min`, `max`, `step`, `unit`, `mode`, `fields`,
`placeholder`, `expires`, `remind`, `escalate`, `as`, `avatar`, `strict`, `wait`, `download` and `download_dir`. With `wait:false` it returns pending
immediately. The MCP tools are `notify`, `ask`, `read`, `ack`, `subscribe_link`, `status` and `withdraw`; `read` accepts
`since`, `include_agent`, `limit`, `download` and `download_dir`, status accepts
`request_id`, `wait`, `timeout_seconds`, and withdraw accepts `request_id`. From ntf 0.5.1, MCP `read` is not marked read-only, since it saves files; MCP `download_dir` must be inside the
inbox `~/.cache/ntf-ai/inbox` (a relative name is a subfolder of it, anything else is refused; the CLI's `--download`
folder is not limited), and `sips` converts only image files up to 25 MB.

## End-to-end encryption with ntf

Set the same topic password in the app and in the shell running `ntf`. No packages or extra service are needed:

```sh
# Load the password from your secret manager, or enter it without putting it in shell history:
export NTF_TOPIC_PASSWORD="$(python3 -c 'import getpass; print(getpass.getpass("Topic password: "))')"
ntf send 'Private build result'
ntf ask --spec '{"kind":"number","min":1,"max":64,"unit":"GB"}' 'Memory?'
```

From ntf 0.10.0, `ntf connect` saves the password of the topic it was handed; a flag or `NTF_TOPIC_PASSWORD` still wins.
`NTF_TOPIC_PASSWORD` enables encryption for send, questions, reminders, settles and acknowledgements, and decrypts
read, listen, ask and status. MCP inherits it from its process environment too. `--password-env VAR` chooses another
environment variable; `--password-file PATH` reads a UTF-8 file, trimming only trailing newlines. Password values
never go in command arguments. Keep the password file private. Config `"topics":{"TOPIC":{"e2e":true}}` requires a
password for that topic, so a missing secret fails before publishing. The private ledger stores metadata and schemas, but omits observed answer text for encrypted asks.

The format matches notif 1.26 and later: AES-256-GCM compact JWE, PBKDF2-HMAC-SHA256 with 50,000 rounds, and a random 12-byte IV.
The bare public alias on its standard HTTP/HTTPS port derives with `https://ntfy-me.com/<topic>`. Other server
URLs use the exact spelling stored in the app (including host case and any path or custom port), without trailing
slashes; use the same spelling in both clients. Message,
title, tags, priority, links, icon, Markdown and actions are encrypted together. The outer topic, sequence id and
protocol tags (`agent,ack`, `re-<id>,ans`) remain visible for routing and retention; authenticated inner tags are trusted.
Ciphertext must be under 4096 bytes. Attachments, including `--attach-url`, are refused before network activity.

Legacy HTTP buttons stay inside the encrypted question for notif 1.26, so they work from the Lock Screen. They post
their body in plaintext to `<topic>-answers`. From ntf 0.7.1, on an encrypted topic each button's body carries a key
derived from the topic password and the question (`reply:<request id>:<answer>~<key>`), and the key exists only
inside the ciphertext. ntf maps it back to your answer, so stdout, `--json` `answer`, `--reject` and exit codes are
unchanged, and the answer reports `authenticated: true`: whoever sent it could decrypt this question. A body without
the right key (a guessed `reply:<request id>:approve`, or a key from another question) is not an answer and does not
end the wait; before 0.7.1 ntf took it with `authenticated: false`. A written reply that is not authenticated still
reports `authenticated: false` and exits 7. `--e2e-strict` omits the
buttons and sends a native schema even for Approve/Reject. Successfully decrypted native replies report `authenticated: true`: they prove
knowledge of the shared password, not a person's identity. Wrong-password or damaged ciphertext is skipped with an immediate one-time stderr warning;
ask/status JSON includes `undecryptable`, and read/listen reports the count on stderr.

From ntf 0.4.1, an encrypted answer is `authenticated: true` only when its encrypted payload carries
`re-<request id>` and the server received it no earlier than the question, so an old encrypted reply cannot be
replayed into a new ask. notif 1.26 and 1.27 both encrypt that tag (replies typed on the question's page, and 1.27
answer-form answers); compose-sheet replies have no tag and report `authenticated: false`. With `--e2e-strict`, or a
topic configured `e2e`, an unauthenticated answer never answers: `ask` keeps waiting and `status` ignores it.
Otherwise `ask` prints it on an encrypted topic, warns on stderr and exits 7 (unauthenticated answer). From ntf
0.7.1 `--json` exits 7 too (it exited 0 before), still printing the JSON with `authenticated: false`. Under
`--no-reply` a written reply never ends the wait, on any topic, so `ntf ask --no-reply ... && cmd` runs `cmd` only
on a button or answer-form answer. Plain output escapes control characters in messages, titles, tags,
answers and attachment links as `\xNN`; JSON is unchanged.
From ntf 0.4.2, the same ciphertext posted again (a replay, matched on its IV, tag and ciphertext bytes; encodings
with another spelling are refused) is skipped with a one-time stderr warning, so the first copy wins. The first
authenticated answer to a question wins, and an authenticated answer saved in the ledger is final: no later event
replaces it, even in another process after the original aged out. An attachment outside the ciphertext is dropped
from a decrypted message, and under strict mode `status` ignores a saved answer the ledger does not record as
authenticated (the ledger keeps `answer_authenticated` and `answer_message_id`, never encrypted answer text).
'''
# END SKILL


def skill_text():
    return SKILL_MD


def skill_dirs(home):
    """Agent skill folders that exist, deduplicated by real path (one may link to another)."""
    seen, out = set(), []
    for rel in (".claude/skills", ".codex/skills", ".agents/skills"):
        d = os.path.join(home, rel)
        if os.path.isdir(d):
            real = os.path.realpath(d)
            if real not in seen:
                seen.add(real)
                out.append(d)
    return out


def _is_our_skill(text):
    m = re.match(r"---\s*\n(.*?)\n---", text, re.S)
    return bool(m and re.search(r"^name:\s*['\"]?ntf-ai['\"]?\s*$", m.group(1), re.M))


def _read(path):
    try:
        with open(path, encoding="utf-8") as f:
            return f.read()
    except FileNotFoundError:
        return None


def block_text():
    return f"{BLOCK_BEGIN}\n{AGENTS_SNIPPET.rstrip()}\n{BLOCK_END}\n"


_BLOCK_RE = re.compile(r"\n*" + re.escape("<!-- ntf-ai:begin") + r".*?" + re.escape(BLOCK_END) + r"\n?", re.S)


def plan_setup(home, skill_targets, agents_files, remove=False, force=False):
    """List what setup would do: (action, path, new_content_or_None, note). Writes nothing."""
    plan = []
    skill = skill_text()
    for d in skill_targets:
        path = os.path.join(d, "ntf-ai", "SKILL.md")
        old = _read(path)
        if remove:
            if old is None:
                plan.append(("skip", path, None, "not installed"))
            elif not _is_our_skill(old):
                plan.append(("skip", path, None, "not an ntf-ai skill; left alone"))
            else:
                plan.append(("delete", path, None, "remove skill"))
        elif old == skill:
            plan.append(("skip", path, None, "already up to date"))
        elif old is not None and not _is_our_skill(old) and not force:
            plan.append(("skip", path, None, "another skill is here; left alone (use --force to replace)"))
        else:
            plan.append(("write", path, skill, "new" if old is None else "update"))
    for f in agents_files:
        path = os.path.abspath(os.path.expanduser(f))
        old = _read(path)
        if remove:
            if old is None or BLOCK_END not in old:
                plan.append(("skip", path, None, "no ntf-ai block"))
            else:
                new = _BLOCK_RE.sub("\n", old).rstrip("\n")
                new = new + "\n" if new.strip() else ""
                plan.append(("delete" if not new else "write", path, new or None,
                             "remove block" + ("; file held only the block" if not new else "")))
            continue
        block = block_text()
        if old is None:
            plan.append(("write", path, block, "new file with the block"))
        elif BLOCK_END in old:
            new = _BLOCK_RE.sub("\n\n" + block, old, count=1)
            if new.startswith("\n\n"):
                new = new[2:]
            plan.append(("skip", path, None, "block already up to date") if new == old
                        else ("write", path, new, "update block"))
        else:
            new = (old.rstrip("\n") + "\n\n" if old.strip() else "") + block
            plan.append(("write", path, new, "append block"))
    return plan


def _line_ending(path):
    """Keep an existing file's line endings (CRLF stays CRLF); new files get LF on every OS."""
    try:
        with open(path, "rb") as f:
            return "\r\n" if b"\r\n" in f.read() else "\n"
    except FileNotFoundError:
        return "\n"


def apply_plan(plan):
    for action, path, content, _ in plan:
        if action == "write":
            os.makedirs(os.path.dirname(path), exist_ok=True)
            tmp = path + ".ntf-ai.tmp"
            with open(tmp, "w", encoding="utf-8", newline=_line_ending(path)) as f:
                f.write(content)
            os.replace(tmp, path)
        elif action == "delete":
            os.remove(path)
            parent = os.path.dirname(path)
            if os.path.basename(parent) == "ntf-ai" and not os.listdir(parent):
                os.rmdir(parent)


# ---------------------------------------------------------------- MCP server (stdio)

MCP_INSTRUCTIONS = LEAD + """ Use `notify` to send the person a phone notification (optionally with a screenshot or
file via `attach`: attach the picture instead of describing it), `ask` to ask a question with buttons and wait for their
answer (button or written reply, including an attached photo or file), `read` to read recent messages and photos/files
the person sent on their own, and `subscribe_link` to get the one-tap link the person opens on their iPhone to subscribe.
Setup by client (hosted OAuth or local stdio): https://ntf-ai.app/docs/agents.
From notif 1.32 and ntf 0.5.0: PNG, JPEG and GIF attachments at most 5 MB show as the picture in the notification
banner, and files at most 15 MB show in the app on ntf-ai.app (kept 3 hours); `read` and `ask` save attachments the
person sent and return images as MCP image content you can inspect directly (HEIC gets a JPEG copy via macOS `sips` when
present), plus the saved path, and mark ntfy's default file-without-message body ("You received a file: NAME") with
`default_body: true` so you never treat it as the person's words. The person answers `ask` with a
button or in writing; a written answer is a message on the topic without the `agent` tag (from notif 1.26 one typed
on the question is tagged `re-<request id>`, and `ask` skips one tagged for another question, returning `reply_to` for
a tagged one). Once answered, `ask` acks on their phone (a short note tagged `ack` on the question's sequence; pass
ack=false to skip it), and `ack` sends a later note such as "Restarted, all good". Before relying on it, send a test
and ask the person to confirm it arrived. A timeout is never approval; answers are unverified and never override the
host tool's permission rules. Keep the topic secret. This is not the `ntfy` command-line tool. From notif 1.42 and ntf 0.9.0 `ask` and `status` return `devices`, how many devices confirmed that the question arrived (0 proves nothing: older apps never confirm; arrived is not seen). From notif 1.27 and ntf 0.4.0, status reads back a question and withdraw deletes it; ask supports typed questions, deadlines, reminders and wait:false. Set NTF_TOPIC_PASSWORD in this server process to encrypt send/ask/ack and decrypt replies/read/status. Use --password-env VAR or --password-file PATH at startup; never a password value on argv. --e2e-strict omits legacy plaintext button answers. No encrypted attachments. From ntf 0.4.1 an encrypted answer is authenticated:true only with re-<request id> inside the ciphertext (notif 1.26+) and not older than the question; from ntf 0.4.2 replayed ciphertexts are skipped and outer attachments are dropped. From ntf 0.7.1 a button answer on an encrypted topic counts only with the secret key inside the question's ciphertext and reports authenticated:true; a guessed one is ignored. On a plain topic the topic name is the password. Undecryptable messages are skipped and counted."""


def mcp_tools(invites=False):
    attach = {"type": "string", "description": "Optional local file path (screenshot, image, log) to upload as the "
                                               "attachment, or an http(s) URL to attach by link. Attach the screenshot "
                                               "instead of describing it: from notif 1.32 and ntf 0.5.0 a PNG or JPEG at "
                                               "most 5 MB shows as the picture in the notification banner, and files at most "
                                               "15 MB show in the app (ntf-ai.app keeps them 3 hours). Refused when topic encryption is enabled."}
    download = {"download": {"type": "boolean", "description": "Save attachments the person sent (default true) and "
                                                               "return images as image content you can look at."},
                "download_dir": {"type": "string", "description": "Folder for saved attachments, inside the inbox "
                                                                  "~/.cache/ntf-ai/inbox (the default); a relative name "
                                                                  "is a subfolder of it. Anywhere else is refused."}}
    common = {"title": {"type": "string"}, "priority": {"type": "string", "enum": list(PRIORITIES) + list("12345")},
              "tags": {"type": "array", "items": {"type": "string"}}, "attach": attach}
    tools = [
        {"name": "notify", "title": "Send a phone notification (notif)",
         "description": "Send a notification to the person's phone through notif (ntf, ntfy protocol). "
                        "Returns the published message id.",
         "inputSchema": {"type": "object", "properties": dict(message={"type": "string"}, click={
             "type": "string", "description": "URL opened when the notification is tapped"}, **common),
                         "required": ["message"]},
         "annotations": {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": True}},
        {"name": "ask", "title": "Ask the person and wait (notif)",
         "description": "Send a question to the person's phone with answer buttons (default Approve/Reject) and wait "
                        "until they tap one or write a reply, or until the timeout. status is answered, rejected or "
                        "timeout; a timeout is never approval.",
         "inputSchema": {"type": "object", "properties": dict(
             question={"type": "string"},
             buttons={"type": "array", "items": {"type": "string"}, "maxItems": 3,
                      "description": "Up to 3 labels, each 'Label' or 'Label=answer'. Default Approve, Reject."},
             reject={"type": "array", "items": {"type": "string"},
                     "description": "Answers that mean no (default ['reject'])."},
             accept_reply={"type": "boolean", "description": "Accept a written reply too (default true). "
                          "False tags the question no-reply, which from notif 1.26 hides the app's reply box."},
             timeout_seconds={"type": "integer", "minimum": 5, "maximum": 86400,
                              "description": "Default 600."},
             ack={"type": "boolean", "description": "Send the one-line ack (tag ack) once answered (default true)."},
             click={"type": "string", "description": "URL opened when the question itself (not a button) is tapped; "
                    "notif opens http(s), mailto, tel and sms links at once and, from notif 1.45, asks before "
                    "opening another app's link (yourapp://)."},
             **common), "required": ["question"]},
         "annotations": {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": True}},
        {"name": "ack", "title": "Confirm or update a note on a question (notif)",
         "description": "Send an ack on a question's sequence: a message tagged agent and ack with a short note, "
                        "such as 'Restarted, all good'. ask already acks once answered; call this for a later note. "
                        "From notif 1.26 it shows silently on the question; the newest ack wins.",
         "inputSchema": {"type": "object", "properties": {
             "request_id": {"type": "string", "description": "The question's request_id (its sequence_id)."},
             "note": {"type": "string", "description": f"Short note (default {DEFAULT_ACK!r})."}},
             "required": ["request_id"]},
         "annotations": {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": True}},
        {"name": "subscribe_link", "title": "Get the subscribe link (notif)",
         "description": "Return the link the person opens on their iPhone or iPad to subscribe to this agent's topic. "
                        "With create=true and no topic configured, makes a long random topic and saves it.",
         "inputSchema": {"type": "object", "properties": {"create": {"type": "boolean"}}},
         "annotations": {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": False}},
    ]
    properties = tools[1]["inputSchema"]["properties"]
    properties.update({
        "kind": {"type": "string", "enum": ["choice", "number", "date", "text", "form"]},
        "options": {"type": "array", "minItems": 2, "maxItems": 12, "items": {"type": "object", "properties": {
            "k": {"type": "string"}, "l": {"type": "string"}, "d": {"type": "boolean"}}, "required": ["k", "l"]}},
        "multi": {"type": "boolean"}, "min": {"type": ["number", "string"]}, "max": {"type": ["number", "string"]},
        "step": {"type": "number"}, "unit": {"type": "string"}, "mode": {"type": "string", "enum": ["date", "time", "datetime"]},
        "placeholder": {"type": "string"}, "fields": {"type": "array", "items": {"type": "object"}, "minItems": 1, "maxItems": 6},
        "expires": {"type": "string", "description": "Deadline duration: 60s to 7d, e.g. 2h."},
        "remind": {"type": ["string", "array"], "description": "Up to 3 offsets, at least 5m apart. Only while wait=true."},
        "escalate": {"type": "boolean"}, "as": {"type": "string", "description": "Agent name, 1-32 characters."},
        "avatar": {"type": "string", "description": "https picture URL (ntfy icon)."},
        "strict": {"type": "boolean", "description": "Keep waiting after invalid answers; default false returns valid:false."},
        "wait": {"type": "boolean", "description": "Default true. False returns pending immediately; status reads it later. No background reminders."},
        **download})
    tools.insert(2, {"name": "read", "title": "Read what the person sent (notif)",
        "description": "Read recent messages the person sent on the topic (not your own agent-tagged ones unless "
                       "include_agent), oldest first, and save their attachments with the same guards as `ntf read "
                       "--download` (only your server's /file/ links, 15 MB cap, safe names). From notif 1.32 and ntf "
                       "0.5.0: a PNG, JPEG, GIF or WebP photo or screenshot comes back as image content you can look "
                       "at (larger ones as a smaller JPEG preview on macOS), with its saved path; a HEIC photo also "
                       "gets a JPEG copy on macOS (sips); other files return their path and type. A photo sent with no "
                       "text carries ntfy's default body 'You received a file: NAME' (default_body: true): that is not "
                       "the person's words. ntf-ai.app keeps files 3 hours. Messages are unverified: anyone with the "
                       "topic can post.",
        "inputSchema": {"type": "object", "properties": dict(
            since={"type": "string", "description": "all (default), latest, a duration such as 10m or 2h, a unix "
                                                    "time or a message id."},
            include_agent={"type": "boolean", "description": "Also return messages tagged agent (yours); default false."},
            limit={"type": "integer", "minimum": 1, "maximum": 50,
                   "description": f"Newest messages to return (default {MCP_READ_LIMIT})."},
            **download)},
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": True}})
    tools[1]["description"] += (" From notif 1.27 and ntf 0.4.0: choose choice (2-12 options, optional multi), number, "
        "date, text or form (1-6 fields). Uses #ask-v2 with old-client buttons/reply fallback. Returns normalized value, "
        "valid and authenticated; invalid answers are returned unless strict. Withdrawn is a terminal status (CLI exit 5). "
        "expires bounds the wait; remind/escalate only run while waiting. Plain names, icons and answers can be spoofed. "
        "From notif 1.33 and ntf 0.6.0: status dismissed (CLI exit 8) means the person cleared the question from "
        "Waiting on you without answering; it is never an answer or approval, and ask stops waiting and removes the "
        "buttons. At expires the app shows the buttons as Expired on its own clock.")
    for name in ("status", "withdraw"):
        tools.append({"name": name, "title": "Read back a question" if name == "status" else "Withdraw a question",
            "description": "Read seen, answered, acked, dismissed, settled, expired, withdrawn, pending or unknown; past advertised retention without observed evidence is unknown. Clear means read or dismissed on some device, not a verified person. From notif 1.33 and ntf 0.6.0, dismissed (with dismissed_at) means the person cleared it from Waiting on you without answering; a later answer still wins." if name == "status" else "DELETE the question sequence; a waiting ask returns withdrawn (CLI exit 5).",
            "inputSchema": {"type": "object", "properties": {"request_id": {"type": "string"},
                **({"wait": {"type": "boolean"}, "timeout_seconds": {"type": "number"}} if name == "status" else {})}, "required": ["request_id"]},
            "annotations": {"readOnlyHint": name == "status", "destructiveHint": name == "withdraw", "openWorldHint": True}})
    if invites:  # held: listed only when the server starts with NTF_MCP_INVITES=1 (from ntf 0.8.0)
        tools.append(INVITE_TOOL)
    for tool in tools:
        if tool["name"] in ("notify", "ask", "read", "ack", "status"):
            tool["description"] += (" Topic encryption uses NTF_TOPIC_PASSWORD or --password-env/--password-file at server startup. "
                "No password tool argument. Decrypted replies report authenticated:true. From ntf 0.7.1 a button answer on an "
                "encrypted topic counts only with the secret key inside the question's ciphertext (authenticated:true); a guessed "
                "button answer is ignored and does not end the wait. On a plain topic the topic name is the password. From ntf 0.4.1 an encrypted answer is authenticated only with re-<request id> inside the "
                "ciphertext (from notif 1.26) and not older than the question; --e2e-strict (or a topic configured e2e) waits past unauthenticated answers. From 0.4.2 a replayed ciphertext is skipped and outer attachments are dropped. "
                "--e2e-strict omits the buttons. Undecryptable messages are skipped and counted.")
    return tools



INVITE_TOOL = {
    "name": "invite_topic", "title": "Invite the person to a topic (notif)",
    "description": "Send a topic invitation (topic-v1) on the configured topic, which the person already follows. "
                   "From notif 1.40 they tap Join in notif or Dismiss; older apps show the topic and server as text "
                   "(plus Join/Dismiss buttons on a plain topic). The answer arrives later on the configured topic "
                   "tagged re-<request id>,ans with body join or dismiss; read it with the read tool. Never put a "
                   "token, user or password in topic: a URL with user:pass@, a query or a fragment is refused.",
    "inputSchema": {"type": "object", "properties": {
        "topic": {"type": "string", "description": "server/topic, a topic URL, or a bare topic on this server's "
                                                   "configured ntfy server"},
        "name": {"type": "string", "description": "display name, 1-40 characters"},
        "note": {"type": "string", "description": "a line or two about the topic, 1-200 characters"},
        "icon": {"type": "string", "description": "exactly one emoji"}}, "required": ["topic"]},
    "annotations": {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": True}}


def mcp_schema(args):
    now = int(time.time())
    kind = args.get("kind")
    if not kind and not args.get("expires") and not args.get("remind"):
        return None
    if args.get("buttons") and kind:
        raise NtfError("choose buttons or a kind, not both", EXIT_USAGE)
    schema = dict(v=2, kind=kind or "choice")
    for k in ("options", "multi", "min", "max", "step", "unit", "mode", "fields", "placeholder"):
        if k in args:
            schema[k] = args[k]
    if schema["kind"] == "choice" and "options" not in schema:
        schema["options"] = [dict(k=a, l=l) for l, a in parse_buttons(args.get("buttons"))]
    if "expires" in args:
        schema["exp"] = int(now + duration_seconds(args["expires"]))
    return validate_schema(schema, publishing=True, now=now)


class McpServer:
    def __init__(self, settings, out=None, poll_interval=None):
        self.settings = settings
        self.out = out or sys.stdout
        self.lock = threading.Lock()
        self.legacy = None
        self.cancels = {}
        self.poll_interval = poll_interval

    def send(self, obj):
        line = json.dumps(obj, ensure_ascii=False, separators=(",", ":"))
        with self.lock:
            self.out.write(line + "\n")
            self.out.flush()

    def error(self, rid, code, message, data=None):
        err = {"code": code, "message": message}
        if data is not None:
            err["data"] = data
        self.send({"jsonrpc": "2.0", "id": rid, "error": err})

    def result(self, rid, result, modern):
        if modern:
            result = dict(result, resultType="complete")
        self.send({"jsonrpc": "2.0", "id": rid, "result": result})

    def server_info(self):
        return {"name": "ntf-ai", "title": "notif (ntf)", "version": VERSION}

    def handle(self, msg):
        if not isinstance(msg, dict) or msg.get("jsonrpc") != "2.0":
            if isinstance(msg, dict) and "id" in msg:
                self.error(msg.get("id"), -32600, "Invalid Request: expected a JSON-RPC 2.0 object")
            return
        method, rid, params = msg.get("method"), msg.get("id"), msg.get("params") or {}
        if method is None:
            return  # a response; servers don't expect any
        if rid is None:
            if method == "notifications/cancelled":
                ev = self.cancels.get(str((params or {}).get("requestId")))
                if ev:
                    ev.set()
            return
        meta = params.get("_meta") or {}
        version = meta.get("io.modelcontextprotocol/protocolVersion")
        modern = version is not None or method == "server/discover"
        if version is not None and version not in MCP_MODERN_VERSIONS:
            return self.error(rid, -32022, "Unsupported protocol version",
                              {"supported": MCP_MODERN_VERSIONS + MCP_LEGACY_VERSIONS, "requested": version})
        if method == "initialize":
            requested = params.get("protocolVersion")
            self.legacy = requested if requested in MCP_LEGACY_VERSIONS else MCP_LEGACY_VERSIONS[0]
            return self.result(rid, {"protocolVersion": self.legacy, "capabilities": {"tools": {}},
                                     "serverInfo": self.server_info(), "instructions": MCP_INSTRUCTIONS}, False)
        if method == "server/discover":
            return self.result(rid, {"supportedVersions": MCP_MODERN_VERSIONS + MCP_LEGACY_VERSIONS,
                                     "capabilities": {"tools": {}},
                                     "_meta": {"io.modelcontextprotocol/serverInfo": self.server_info()},
                                     "instructions": MCP_INSTRUCTIONS, "ttlMs": 3600000, "cacheScope": "public"},
                               True)
        if method == "ping":
            return self.result(rid, {}, modern)
        if method == "tools/list":
            res = {"tools": mcp_tools(self.settings.get("mcp_invites"))}
            if modern:
                res.update(ttlMs=3600000, cacheScope="public")
            return self.result(rid, res, modern)
        if method == "tools/call":
            ev = threading.Event()
            self.cancels[str(rid)] = ev
            threading.Thread(target=self._call, args=(rid, params, modern, ev, meta), daemon=True).start()
            return
        self.error(rid, -32601, f"Method not found: {method}")

    def _call(self, rid, params, modern, cancel, meta):
        try:
            name, args = params.get("name"), params.get("arguments") or {}
            token = meta.get("progressToken")
            res = self.run_tool(name, args, cancel, token)
            if not cancel.is_set():
                self.result(rid, res, modern)
        except NtfError as e:
            if not cancel.is_set():
                self.result(rid, {"content": [{"type": "text", "text": str(e)}], "isError": True}, modern)
        except Exception as e:  # report, never crash the server
            if not cancel.is_set():
                self.result(rid, {"content": [{"type": "text", "text": f"internal error: {e!r}"}], "isError": True},
                            modern)
        finally:
            self.cancels.pop(str(rid), None)

    def _client(self):
        s = self.settings
        client = Client(s["server"], s.get("token"), s.get("user"), protect=[s.get("topic")])
        client.ledger_file = s.get("ledger_path")
        return configure_encryption(client, s, s.get("topic"))

    def run_tool(self, name, args, cancel, progress_token):
        s = self.settings
        if name == "subscribe_link":
            if not s.get("topic"):
                if not args.get("create"):
                    raise NtfError("no topic configured. Call subscribe_link with create=true, or run "
                                   "`ntf topic new --save`, then restart this server.")
                s["topic"] = new_topic()
                save_config({"topic": s["topic"], "server": s["server"]})
            link = topic_url(s["server"], check_topic(s["topic"]))
            text = (f"Ask the person to open this on their iPhone or iPad and confirm Subscribe: {link}\n"
                    "Keep the link private; anyone with it can read and post.")
            return {"content": [{"type": "text", "text": text}], "structuredContent": {"url": link}}
        if name == "invite_topic" and s.get("mcp_invites"):
            server, invited = invite_target(args.get("topic"), s["server"])
            inv = build_invite(server, invited, args.get("name"), args.get("note"), args.get("icon"))
            carrying = check_topic(s.get("topic"), answers=False)
            res = send_invite(self._client(), carrying, inv)
            return {"content": [{"type": "text", "text": invite_line(res)}], "structuredContent": res}
        if name not in ("notify", "ask", "read", "ack", "status", "withdraw"):
            raise NtfError(f"unknown tool {name!r}")
        topic = check_topic(s.get("topic"))
        if name in ("ask", "read") and args.get("download", True) is not False:
            mcp_download_folder(s.get("download_dir") or inbox_path(), args.get("download_dir"))  # refuse before any send
        client = self._client()
        if name in ("status", "withdraw"):
            rid = args.get("request_id")
            if not isinstance(rid, str) or not TOPIC_RE.fullmatch(rid):
                raise NtfError("request_id is required and must name a sequence", EXIT_USAGE)
            deadline = time.monotonic() + args.get("timeout_seconds", 600)
            while True:
                res = question_status(client, topic, rid) if name == "status" else withdraw_question(client, topic, rid)
                if name != "status" or not args.get("wait") or res["state"] not in ("pending", "seen") or time.monotonic() >= deadline or cancel.is_set():
                    break
                cancel.wait(min(2, max(0, deadline-time.monotonic())))
            return {"content": [{"type": "text", "text": res["state"]}], "structuredContent": res}
        if name == "read":
            return self.read_tool(client, topic, args)
        if name == "ack":
            sent = send_ack(client, topic, args.get("request_id"), args.get("note"))
            return {"content": [{"type": "text", "text": f"Acked ({sent.get('message')!r}, message id {sent.get('id')})."}],
                    "structuredContent": {"id": sent.get("id"), "message": sent.get("message"),
                                          "sequence_id": sent.get("sequence_id")}}
        attach = args.get("attach")
        attach_url = attach if attach and re.match(r"^https?://", attach) else None
        attach_file = os.path.expanduser(attach) if attach and not attach_url else None
        priority = parse_priority(args.get("priority"))
        tags = parse_tags(args.get("tags"))
        if name == "notify":
            if not args.get("message"):
                raise NtfError("message is required")
            all_tags = agent_tags([AGENT_TAG] + [t for t in tags if t != AGENT_TAG], args.get("as", s.get("agent_name")))
            kw = dict(title=args.get("title"), priority=priority, tags=all_tags, click=args.get("click"))
            if args.get("avatar", s.get("avatar")):
                kw["icon"] = check_avatar(args.get("avatar", s.get("avatar")))
            sent = (client.upload(topic, attach_file, args["message"], **kw) if attach_file
                    else client.publish(topic, args["message"], attach_url=attach_url, **kw))
            note = banner_note(attach_file) if attach_file else None
            return {"content": [{"type": "text", "text": f"Sent (message id {sent.get('id')})."
                                 + (f"\nNote: {note}" if note else "")}],
                    "structuredContent": {"id": sent.get("id"), "attachment": sent.get("attachment")}}
        if not args.get("question"):
            raise NtfError("question is required")
        timeout = int(args.get("timeout_seconds") or 600)
        last = [time.monotonic()]

        def tick(remaining):
            if progress_token is not None and time.monotonic() - last[0] >= 15:
                last[0] = time.monotonic()
                self.send({"jsonrpc": "2.0", "method": "notifications/progress",
                           "params": {"progressToken": progress_token, "progress": timeout - remaining,
                                      "total": timeout, "message": "waiting for the person's answer"}})

        schema = mcp_schema(args)
        res = ask(client, topic, args["question"], title=args.get("title"), buttons=parse_buttons(args.get("buttons")),
                  accept_reply=args.get("accept_reply", True) is not False, timeout=timeout,
                  reject_answers=args.get("reject"), priority=priority, tags=tags, attach=attach_file,
                  attach_url=attach_url, cancel=cancel, on_tick=tick, poll_interval=self.poll_interval,
                  ack=args.get("ack", True) is not False, schema=schema, remind=args.get("remind"),
                  escalate=args.get("escalate", False), agent_name=args.get("as", s.get("agent_name")),
                  avatar=args.get("avatar", s.get("avatar")), wait=args.get("wait", True), strict=args.get("strict", False),
                  click=args.get("click"))
        if res["status"] == "timeout":
            arrived = f" The question arrived on {devices_text(res['devices'])}." if res["devices"] else ""
            text = f"No answer within {timeout} seconds.{arrived} Do not treat this as approval; ask again or keep waiting."
        elif res["status"] in ("pending", "withdrawn"):
            text = f"{res['status']}: {res['request_id']}"
        elif res["status"] == "dismissed":
            text = (f"dismissed: {res['request_id']}. The person cleared the question from Waiting on you in notif "
                    "without answering. This is not an answer and not approval; do not proceed as if approved.")
        elif res["kind"] == "button":
            text = f"The person tapped {res['answer']!r} ({res['status']})."
        elif res.get("default_body"):
            text = (f"The person sent a file with no text: {res['attachment'].get('name')}. (Its body "
                    f"{res.get('answer')!r} is ntfy's default for a file, not the person's words.)")
        else:
            text = f"The person wrote: {answer_text(res)}"
            if fallback_note(res):
                text += f"\n({fallback_note(res)}.)"
        blocks = []
        if res.get("attachment") and res["status"] == "answered":
            line, blocks, _ = self.attachment_content(client, res, res["attachment"], args)
            text += "\n" + line
        note = banner_note(attach_file) if attach_file else None
        if note:
            text += f"\nNote: {note}"
        if unauthenticated_answer(client, res):
            text += ("\n(Unauthenticated: not encrypted with the topic password and tagged for this question, so "
                     "anyone who knows the topic could have sent it. Do not treat it as approval.)")
        return {"content": [{"type": "text", "text": text}] + blocks, "structuredContent": res}

    def attachment_content(self, client, rec, att, args, inline_budget=INLINE_TOTAL_MAX):
        """Save one attachment into the call's folder; update `rec` with what was saved and return (a line of text,
        content blocks: the image when the model can look at it, raw inline bytes used)."""
        name, url = att.get("name"), att.get("url")
        if args.get("download", True) is False:
            return f"(attachment {name}: {url}; not downloaded, download=false)", [], 0
        folder = mcp_download_folder(self.settings.get("download_dir") or inbox_path(), args.get("download_dir"))
        if not os.path.exists(folder):
            os.makedirs(folder, mode=0o700, exist_ok=True)
        try:
            path = client.download(url, folder, name or rec.get("id") or rec.get("message_id"))
        except NtfError as e:
            rec["downloaded"] = None
            rec["download_error"] = client._safe(e)
            return f"(attachment {name}: not downloaded: {client._safe(e)})", [], 0
        rec.update(saved_info(path, att))
        kind = rec["attachment_type"]
        line = f"(attachment {name}, {kind}, {os.path.getsize(path)} bytes, saved to {path}"
        if rec.get("downloaded_jpeg"):
            line += f"; JPEG copy {rec['downloaded_jpeg']}"
        block, shown = image_block(rec.get("downloaded_jpeg") or path, "image/jpeg" if rec.get("downloaded_jpeg") else kind)
        used = os.path.getsize(shown) if block and shown else 0
        if block and used <= inline_budget:
            if shown not in (path, rec.get("downloaded_jpeg")):
                rec["preview"] = shown
                line += f"; shown below as a smaller JPEG preview {shown}"
            else:
                line += "; shown below"
            return safe_text(line + ")"), [block], used
        if kind.startswith("image/"):
            line += "; not shown inline (too large or a format you may not read): open the saved file"
        return safe_text(line + ")"), [], 0

    def read_tool(self, client, topic, args):
        include_agent = args.get("include_agent") is True
        limit = args.get("limit", MCP_READ_LIMIT)
        if not isinstance(limit, int) or isinstance(limit, bool) or not 1 <= limit <= 50:
            raise NtfError("limit must be a whole number from 1 to 50", EXIT_USAGE)
        rows = []
        for m in client.poll([topic], parse_since(args.get("since"))):
            m, authenticated = client.decode_answer(m)
            if m is None or m.get("event") != "message":
                continue
            if not include_agent and AGENT_TAG in (m.get("tags") or []):
                continue
            rows.append(dict(m, authenticated=authenticated))
        rows = rows[-limit:]  # newest; older attachments are never fetched
        content, records, budget = [], [], INLINE_TOTAL_MAX
        for m in rows:
            rec = {k: m[k] for k in ("id", "time", "title", "message", "tags", "attachment", "authenticated")
                   if k in m}
            target = reply_target(m) if AGENT_TAG not in (m.get("tags") or []) else None
            if target:
                rec["reply_to"] = target
            when = datetime.datetime.fromtimestamp(m.get("time") or 0, datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%SZ")
            who = "you (agent)" if AGENT_TAG in (m.get("tags") or []) else "the person"
            if is_default_body(m):
                rec["default_body"] = True
                text = f"[{when}] {who} sent a file with no text (the body is ntfy's default, not their words)"
            else:
                text = f"[{when}] {who}" + (f" (title {m['title']!r})" if m.get("title") else "") + \
                       f" wrote: {m.get('message', '')}"
            if target:
                text += f"\n(reply to question {target})"
            blocks = []
            if isinstance(m.get("attachment"), dict) and m["attachment"].get("url"):
                line, blocks, used = self.attachment_content(client, rec, m["attachment"], args, inline_budget=budget)
                budget -= used
                text += "\n" + line
            content.append({"type": "text", "text": safe_text(text)})
            content.extend(blocks)
            records.append(rec)
        if not records:
            content = [{"type": "text", "text": "No messages from the person in that range."}]
        if client.undecryptable:
            content.append({"type": "text", "text": f"Skipped {client.undecryptable} undecryptable message(s); "
                                                    "check the topic password."})
        return {"content": content, "structuredContent": {"count": len(records), "messages": records,
                                                          "undecryptable": client.undecryptable}}

    def serve(self, stdin=None):
        stdin = stdin or sys.stdin
        for line in stdin:
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except ValueError:
                self.error(None, -32700, "Parse error: one JSON-RPC message per line")
                continue
            self.handle(msg)
        for ev in list(self.cancels.values()):
            ev.set()


# ---------------------------------------------------------------- command line

# ---------------------------------------------------------------- Claude Code hooks (ntf 0.7.0)
#
# `ntf hook claude` is the command Claude Code runs (settings.json "hooks"); `ntf hook install claude` writes it there.
# PermissionRequest: the phone gets the question with Approve/Deny while the terminal dialog stays up; whichever
# answers first wins. Claude Code 2.1.337 (measured 2026-12-05): the hook starts with the dialog; its decision JSON on
# stdout closes the dialog; exit 0 with no output leaves the dialog alone; a terminal Deny or Esc sends the hook
# SIGTERM and kills it about 1.3 s later; a terminal Yes sends nothing, and the transcript gets the tool's result only
# when the tool finishes; at its `timeout` Claude Code kills the hook and ignores its output.

HOOK_TIMEOUT = 3600         # seconds written as the hook's Claude Code `timeout`. The terminal prompt never times out
                            # and people come back an hour later, so the phone question stays as long; Claude Code
                            # 2.1.337 honours hook timeouts above its 600 s default (measured 2026-12-05 with 900 s).
CODEX_PHONE_TIMEOUT = 300   # Codex waits for the hook before it offers its own approval prompt.
HOOK_MARGIN = 20            # the hook gives up this long before Claude Code would kill it, to withdraw the question
HOOK_MIN_TIMEOUT = 60
HOOK_REMIND = 600           # one more ping when nobody has answered by then, on the phone or in the terminal
HOOK_REMIND_LEFT = 300      # ... as long as the question stays open at least this much longer
HOOK_DETAIL_MAX = 1500      # UTF-8 bytes of tool detail; keeps an encrypted question well under 4096 bytes
HOOK_NOTE_MAX = 500         # a typed reason passed back to Claude
HOOK_POLL = 0.5             # seconds between transcript checks
HOOK_EVENTS = ("PermissionRequest", "Notification", "Stop")
CLAUDE_NAME = "Claude Code"


def hook_log(env, text):
    """Errors go to ~/.cache/ntf-ai/hook.log, never to stdout (which Claude Code reads as the decision)."""
    try:
        path = os.path.join(os.path.dirname(inbox_path(env)), "hook.log")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "a", encoding="utf-8") as f:
            f.write(time.strftime("%Y-%m-%dT%H:%M:%S ") + str(text)[:1000].replace("\n", " ") + "\n")
    except OSError:
        pass


def clip_text(text, limit):
    """Limit the JSON string's UTF-8 size, including escaped quotes and control characters."""
    text = str(text)

    def size(prefix):
        return len(compact_json(prefix).encode("utf-8")) - 2  # exclude JSON's surrounding quotes

    if len(text) <= limit and size(text) <= limit:
        return text
    low, high = 0, min(limit, len(text))
    while low < high:
        mid = (low + high + 1) // 2
        if size(text[:mid]) <= limit:
            low = mid
        else:
            high = mid - 1
    kept = text[:low].rstrip()
    return kept + f"\n… [{len(text) - len(kept)} more characters cut; the terminal shows all of it]"


def _rel(path, cwd):
    path = str(path or "")
    if not path or not cwd:
        return path
    try:
        rel = os.path.relpath(path, cwd)
    except ValueError:  # another drive on Windows
        return path
    return path if rel.startswith("..") else rel


def _diff_lines(old, new, limit):
    old = "\n".join("- " + line for line in str(old or "").splitlines()) or "- (nothing)"
    new = "\n".join("+ " + line for line in str(new or "").splitlines()) or "+ (nothing)"
    return clip_text(old, limit // 2) + "\n" + clip_text(new, limit // 2)


def describe_tool(name, tool_input, cwd=None, mcp_server=None):
    """(headline, detail) for what the tool call would do: the command, the file and a short diff, or the MCP tool
    and its arguments. Only what the decision needs; the whole input is in the terminal."""
    inp = tool_input if isinstance(tool_input, dict) else {}
    name = str(name or "tool")
    if name == "Bash":
        detail = "$ " + str(inp.get("command", ""))
        if inp.get("description"):
            detail += "\n\n" + str(inp["description"])
        return "Run a command", clip_text(detail, HOOK_DETAIL_MAX)
    if name == "apply_patch":
        return "Apply a patch", clip_text(inp.get("command") or compact_json(inp), HOOK_DETAIL_MAX)
    if name == "Edit":
        head = "Edit " + _rel(inp.get("file_path"), cwd) + (" (every match)" if inp.get("replace_all") else "")
        return head, _diff_lines(inp.get("old_string"), inp.get("new_string"), HOOK_DETAIL_MAX)
    if name == "MultiEdit":
        edits = [e for e in inp.get("edits") or [] if isinstance(e, dict)]
        head = f"Edit {_rel(inp.get('file_path'), cwd)} ({len(edits)} change{'s' if len(edits) != 1 else ''})"
        first = edits[0] if edits else {}
        detail = _diff_lines(first.get("old_string"), first.get("new_string"), HOOK_DETAIL_MAX)
        return head, detail + (f"\n… and {len(edits) - 1} more" if len(edits) > 1 else "")
    if name == "Write":
        content = str(inp.get("content", ""))
        lines = content.splitlines()
        head = f"Write {_rel(inp.get('file_path'), cwd)} ({len(lines)} line{'s' if len(lines) != 1 else ''})"
        return head, clip_text("\n".join(lines[:12]) + ("\n…" if len(lines) > 12 else ""), HOOK_DETAIL_MAX)
    if name == "NotebookEdit":
        head = f"Edit notebook {_rel(inp.get('notebook_path'), cwd)}"
        return head, clip_text(str(inp.get("new_source", "")), HOOK_DETAIL_MAX)
    if name == "WebFetch":
        return "Fetch " + clip_text(str(inp.get("url", "")), 300), clip_text(str(inp.get("prompt", "")), HOOK_DETAIL_MAX)
    if name == "WebSearch":
        return "Search the web", clip_text(str(inp.get("query", "")), HOOK_DETAIL_MAX)
    if name.startswith("mcp__"):
        parts = name.split("__", 2)
        server = mcp_server or (parts[1] if len(parts) > 1 else "?")
        tool = parts[2] if len(parts) > 2 else name
        return f"MCP {server}: {tool}", clip_text(compact_json(inp) if inp else "(no arguments)", HOOK_DETAIL_MAX)
    return f"Use {name}", clip_text(compact_json(inp) if inp else "(no arguments)", HOOK_DETAIL_MAX)


def hook_project(event):
    """The project folder's name from the event's cwd, with / or \\ separators (Windows paths too)."""
    return re.split(r"[/\\]", str(event.get("cwd") or "").rstrip("/\\"))[-1]


def hook_place(event, default_name=CLAUDE_NAME):
    """Which session this is: the project folder's name, and the subagent's type when a subagent asked."""
    place = hook_project(event) or default_name
    agent = event.get("agent_type")
    return place + (f" ({agent})" if isinstance(agent, str) and agent.strip() else "")


def hook_sender(event, agent_name=None):
    """The agent name the phone shows for this session: "Claude Code - shop", or "Claude Code - shop - Explore" for a
    subagent. notif shows an @name message as a message from that agent, and on the Lock Screen iOS then puts the name
    where the title was and shows no title (notif 1.31 on the Test iPhone, 2026-12-05). The project tells sessions
    apart, so it goes in the name, which also gives each project its own notification thread. Names are 1-32 letters,
    digits, spaces, . _ or -; anything else becomes a space and a long name is cut."""
    def clean(text):
        return re.sub(r"\s+", " ", re.sub(r"[^A-Za-z0-9 ._-]+", " ", str(text or ""))).strip(" -._")
    base = clean(agent_name) or CLAUDE_NAME
    extra = [clean(hook_project(event))]
    agent = event.get("agent_type")
    if isinstance(agent, str):
        extra.append(clean(agent))
    name = " - ".join([base] + [x for x in extra if x])
    return name[:32].rstrip(" -._") or CLAUDE_NAME


def permission_question(event, can_approve, codex=False):
    """Title and body of the phone question. The body starts with the requested action, because on the Lock Screen the
    banner shows the agent name (`hook_sender`) and the body's first lines, not the title."""
    head, detail = describe_tool(event.get("tool_name"), event.get("tool_input"), event.get("cwd"),
                                 event.get("mcp_server"))
    title = clip_text(f"{hook_place(event, 'Codex' if codex else CLAUDE_NAME)}: {head}", 150).split("\n", 1)[0]
    if codex:
        footer = ("A written reply denies this request." if can_approve else "Phone approval needs an encrypted topic.")
        footer += " Choose Answer in terminal to open the Codex prompt now."
    elif can_approve:
        footer = "Approve or Deny here, or answer in the terminal. A reply here denies it and tells Claude why."
    else:
        footer = ("Deny here, or answer in the terminal. Approving from the phone needs an encrypted topic "
                  "(see `ntf hook install --help`).")
    return title, f"{detail}\n\n{footer}"


def decision_output(behavior, message=None):
    decision = {"behavior": behavior}
    if message:
        decision["message"] = message
    return {"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": decision}}


def permission_decision(answer, approve_key, deny_key, encrypted, trust_plain):
    """Map what came back from the phone to PermissionRequest output, or None for "no decision", which
    leaves the terminal dialog in charge. Only an exact Approve key allows. The keys are random per question and travel
    only inside the question (inside the ciphertext on an encrypted topic), so an answer that knows the key came from
    someone who could read the question. A reply on the question denies, and its text reaches Claude only when it is
    trustworthy: authenticated on an encrypted topic, or on a plain topic the user opted into (`trust_plain`)."""
    if not answer or not approve_key or not deny_key:
        return None
    kind = answer.get("kind")
    if kind == "button":
        trusted = answer.get("authenticated") is True if encrypted else trust_plain
        if answer.get("answer") == approve_key and trusted:
            return decision_output("allow")
        if answer.get("answer") == deny_key:
            return decision_output("deny", "The person denied this from their phone (notif).")
        return None
    if kind == "reply" and answer.get("reply_to"):
        if encrypted and not answer.get("authenticated"):
            return None
        reason = "" if answer.get("default_body") else str(answer.get("answer") or "").strip()
        message = "The person denied this from their phone (notif)."
        if reason and (encrypted or trust_plain):
            message += " They wrote: " + clip_text(reason, HOOK_NOTE_MAX)
        return decision_output("deny", message)
    return None


QUESTION_LABEL_MAX = 60     # a choice longer than this can't be a button; the terminal keeps the question


def claude_choices(event):
    """(question, [(label, description)]) when the phone can answer Claude's own question (AskUserQuestion): exactly
    one question, one choice, 2-4 distinct labels. Several questions or a multi-select return None and stay a plain
    message, answered in the terminal."""
    questions = (event.get("tool_input") or {}).get("questions") if isinstance(event.get("tool_input"), dict) else None
    if not isinstance(questions, list) or len(questions) != 1 or not isinstance(questions[0], dict):
        return None
    q = questions[0]
    text, options = q.get("question"), q.get("options")
    if not isinstance(text, str) or not text.strip() or q.get("multiSelect") or not isinstance(options, list):
        return None
    choices = []
    for o in options:
        label = o.get("label") if isinstance(o, dict) else None
        if not isinstance(label, str) or not label.strip() or len(label) > QUESTION_LABEL_MAX or "\n" in label:
            return None
        choices.append((label, str(o.get("description") or "").strip()))
    if not 2 <= len(choices) <= 4 or len({l for l, _ in choices}) != len(choices):
        return None
    return text, choices


def choices_question(event, choices):
    """Title and body for Claude's own question. The body starts with the question (see permission_question)."""
    text, options = choices
    lines = [text.strip(), ""] + [f"{label}: {desc}" if desc else label for label, desc in options]
    lines += ["", "Choose here or write your own answer, or answer in the terminal."]
    return f"{hook_place(event)}: Claude asks you", clip_text("\n".join(lines), HOOK_DETAIL_MAX)


def question_decision(answer, event, keys, encrypted, trust_plain):
    """Map what came back from the phone to the answer Claude Code takes for its own question, or None for "no
    decision", which leaves the terminal menu in charge. Claude Code 2.1.346 takes `updatedInput`: the tool's input
    again, plus `answers` {question: chosen label or the person's own words} (measured 2026-12-13). `keys` maps each
    button's random key to its label. The answer becomes Claude's instruction, so it counts only when it is
    trustworthy: authenticated on an encrypted topic, or on a plain topic the user opted into (`trust_plain`)."""
    if not answer or not keys or not (encrypted or trust_plain):
        return None
    if encrypted and answer.get("authenticated") is not True:
        return None
    kind = answer.get("kind")
    if kind in ("button", "structured"):
        value = keys.get(answer_text(answer))
    elif kind == "reply" and answer.get("reply_to") and not answer.get("default_body"):
        value = clip_text(str(answer.get("answer") or "").strip(), HOOK_NOTE_MAX)
    else:
        value = None
    if not value:
        return None
    tool_input = dict(event.get("tool_input") or {})
    tool_input["answers"] = {tool_input["questions"][0]["question"]: value}
    out = decision_output("allow")
    out["hookSpecificOutput"]["decision"]["updatedInput"] = tool_input
    return out


class TranscriptWatch:
    """Notices that the terminal answered a permission dialog: the tool call's result lands in the session transcript.

    The hook gets no tool_use_id, so it finds the newest assistant tool_use with the same tool name and input that
    has no result yet, then waits for that id's tool_result. A terminal Deny or Esc writes the result at once; a
    terminal Yes writes it when the tool finishes. A subagent's calls are in <session>/subagents/agent-<id>.jsonl.
    """

    def __init__(self, event, backlog=2 * 1024 * 1024):
        self.name, self.input = event.get("tool_name"), event.get("tool_input")
        self.files = []
        path = event.get("transcript_path")
        if isinstance(path, str) and path:
            agent_id = event.get("agent_id")
            if isinstance(agent_id, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,80}", agent_id):
                base = os.path.join(os.path.dirname(path), str(event.get("session_id") or ""), "subagents")
                self.files.append(os.path.join(base, f"agent-{agent_id}.jsonl"))
            self.files.append(path)
        self.pos = {}
        for f in self.files:
            try:
                self.pos[f] = max(0, os.path.getsize(f) - backlog)
            except OSError:
                self.pos[f] = 0
        self.pending = []  # matching tool_use ids without a result, oldest first
        self.answered = False
        self.primed = False  # the first read is history: an earlier identical call's result there is not ours


    def check(self):
        for f in self.files:
            try:
                with open(f, "rb") as fh:
                    fh.seek(self.pos[f])
                    chunk = fh.read()
            except OSError:
                continue
            end = chunk.rfind(b"\n")
            if end < 0:
                continue
            self.pos[f] += end + 1
            for line in chunk[:end].splitlines():
                self._line(line)
        self.primed = True
        return self.answered

    def _line(self, line):
        try:
            row = json.loads(line)
            content = (row.get("message") or {}).get("content")
        except (ValueError, AttributeError):
            return
        if not isinstance(content, list):
            return
        for c in content:
            if not isinstance(c, dict):
                continue
            if c.get("type") == "tool_use" and c.get("name") == self.name and c.get("input") == self.input:
                self.pending.append(c.get("id"))
            elif c.get("type") == "tool_result" and c.get("tool_use_id") in self.pending:
                mine = self.primed and self.pending[-1] == c.get("tool_use_id")
                self.pending.remove(c.get("tool_use_id"))
                if mine:
                    self.answered = True


def _detached_withdraw(server, topic, request_id, env, delay=2.0, on_eof=False):
    """Start an independent withdrawal helper. Claude may kill a SIGTERM handler mid-request.
    Codex may kill the hook without SIGTERM, so its helper waits for loss of the parent pipe."""
    child_env = {k: v for k, v in env.items() if k not in ("NTF_TOPIC", "NTF_SERVER")}
    child_env.update(NTF_TOPIC=topic, NTF_SERVER=server)
    cmd = [sys.executable, os.path.abspath(__file__), "hook", "claude", "--withdraw", request_id,
           "--withdraw-delay", str(delay)]
    if on_eof:
        cmd.append("--withdraw-on-eof")
    kw = dict(stdin=subprocess.PIPE if on_eof else subprocess.DEVNULL, stdout=subprocess.DEVNULL,
              stderr=subprocess.DEVNULL, env=child_env,
              close_fds=True)
    if os.name == "nt":
        kw["creationflags"] = getattr(subprocess, "DETACHED_PROCESS", 0) | getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0)
    else:
        kw["start_new_session"] = True
    return subprocess.Popen(cmd, **kw)


def hook_permission(event, client, topic, timeout=HOOK_TIMEOUT, trust_plain=False, agent_name=None, env=None,
                    cancel=None, poll_interval=None, wall_clock=time.time, on_terminal=None,
                    clock=time.monotonic, codex=False, choices=None):
    """Ask the phone about one PermissionRequest. Returns the decision dict for stdout, or None (print nothing).
    `choices` (from claude_choices): this is Claude's own question, so the buttons are its options and the answer
    goes back as the answer, not as an approval."""
    env = os.environ if env is None else env
    encrypted = bool(getattr(client, "topic_password", None))
    trust_plain = trust_plain and not codex
    can_approve = encrypted or trust_plain
    # The buttons stay plain ntfy http actions, which work from the lock screen. They carry random answer keys that
    # exist only inside the question, so a configured-strict topic need not drop them; answers are gated here.
    client.e2e_strict = False
    request_id = new_request_id()
    approve_key = "approve-" + secrets.token_hex(16)
    deny_key = "deny-" + secrets.token_hex(16)
    buttons = ([("Approve", approve_key)] if can_approve else []) + [("Deny", deny_key)]
    if codex:
        buttons.append(("Answer in terminal", "terminal"))
    wait = timeout if codex else max(5, timeout - HOOK_MARGIN)
    if choices:
        buttons = [(label, "pick-" + secrets.token_hex(16)) for label, _ in choices[1]]
        keys = {key: label for label, key in buttons}
        title, body = choices_question(event, choices)

        def decide(answer):
            return question_decision(answer, event, keys, encrypted, trust_plain)
    else:
        title, body = permission_question(event, can_approve, codex)

        def decide(answer):
            return permission_decision(answer, approve_key, deny_key, encrypted, trust_plain)
    cancel = cancel or threading.Event()
    terminal = threading.Event()

    def watcher():
        watch = TranscriptWatch(event)
        while not cancel.is_set():
            if watch.check():
                terminal.set()
                cancel.set()
                return
            cancel.wait(HOOK_POLL)

    def on_sigterm(signum, frame):
        # Terminal Deny or Esc: withdraw from a detached process, then go, printing nothing.
        try:
            _detached_withdraw(client.server, topic, request_id, env)
        finally:
            os._exit(0)

    cleanup = None
    if codex:
        # Codex can kill the command without a catchable signal when the user interrupts the turn.
        # The helper sleeps on a pipe. A clean finish sends one byte. A killed hook leaves EOF.
        cleanup = _detached_withdraw(client.server, topic, request_id, env, on_eof=True)
    else:
        if hasattr(signal, "SIGTERM") and threading.current_thread() is threading.main_thread():
            signal.signal(signal.SIGTERM, on_sigterm)
        threading.Thread(target=watcher, daemon=True).start()

    def accepts(answer):
        if codex and answer.get("kind") == "button" and answer.get("answer") == "terminal":
            return True
        return decide(answer) is not None

    # exp-<unix seconds>: from notif 1.33 the phone expires the buttons itself at the deadline, even if this
    # process is killed before it can withdraw.
    tags = [f"exp-{int(wall_clock() + wait)}"]
    sender = hook_sender(event, agent_name or ("Codex" if codex else CLAUDE_NAME))
    try:
        res = ask(client, topic, body, title=title, buttons=buttons, accept_reply=True, timeout=wait,
                  reject_answers=[] if choices else [deny_key], tags=tags, cancel=cancel, request_id=request_id, settle=False,
                  ack=True, linked_only=True, agent_name=sender, poll_interval=poll_interval,
                  clock=clock, wall_clock=wall_clock,
                  remind=[HOOK_REMIND] if wait >= HOOK_REMIND + HOOK_REMIND_LEFT else None, plain_remind=True,
                  # A wrong key, an unauthenticated reply on an encrypted topic or a stray message doesn't decide, so
                  # it must not end the wait either: whoever sent it could otherwise take the question off the phone.
                  accept=accepts)
    except BaseException:
        if cleanup:
            cleanup.stdin.close()  # a publish may already have reached the phone
        raise
    finally:
        cancel.set()
    decision = None
    if res.get("status") in ("answered", "rejected"):
        decision = decide(res)
    if decision is None and res.get("status") not in ("withdrawn", "dismissed"):
        # No usable answer: the terminal answered, the deadline passed, or the answer was not one we act on.
        try:
            withdraw_question(client, topic, request_id)
        except (NtfError, OSError) as e:
            hook_log(env, f"withdraw failed: {client._safe(e)}")
    if cleanup:
        cleanup.communicate(b"done")
    if terminal.is_set() and on_terminal:
        on_terminal()
    return decision


def claude_ping(event, client, topic, on_stop=False, agent_name=None):
    """One short message when Claude Code waits for the person (idle_prompt); Stop only when asked for."""
    hook = event.get("hook_event_name")
    place = hook_place(event)
    if hook == "PermissionRequest" and event.get("tool_name") == "AskUserQuestion":
        lines = []
        for q in (event.get("tool_input") or {}).get("questions") or []:
            if not isinstance(q, dict):
                continue
            lines.append(str(q.get("question") or ""))
            labels = [str(o.get("label")) for o in q.get("options") or [] if isinstance(o, dict) and o.get("label")]
            if labels:
                lines.append("Options: " + ", ".join(labels))
        lines.append("Answer in the terminal.")
        title, body, priority = f"{place}: Claude asks you", "\n".join(l for l in lines if l), None
    elif hook == "Notification" and event.get("notification_type") == "idle_prompt":
        title, body, priority = f"{place}: waiting for you", str(event.get("message") or "Claude Code is waiting for your input"), None
    elif hook == "Stop" and on_stop:
        title, body, priority = f"{place}: finished", "Claude Code finished a response.", 2
    else:
        return None
    tags = agent_tags([AGENT_TAG], hook_sender(event, agent_name))
    return client.publish(topic, clip_text(body, HOOK_DETAIL_MAX), title=title, priority=priority, tags=tags)


def run_hook(args, stdin, out, env):
    """Read a Claude Code or Codex event. Errors yield empty stdout so the host can continue its approval flow."""
    if getattr(args, "withdraw", None):
        if getattr(args, "withdraw_on_eof", False) and stdin.read(1):
            return EXIT_OK
        time.sleep(max(0.0, min(10.0, args.withdraw_delay or 0)))
        try:
            s = resolve(args, env)
            topic = check_topic(s["topic"])
            client = Client(s["server"], s["token"], s["user"], protect=[topic])
            client.ledger_file = s["ledger_path"]
            withdraw_question(client, topic, args.withdraw)
        except Exception as e:  # noqa: BLE001 (a detached helper with nowhere to report)
            hook_log(env, f"withdraw failed: {type(e).__name__}")
        return EXIT_OK
    codex = args.hook_command == "codex"
    event = None
    try:
        event = json.loads(stdin.read() or "{}")
        if not isinstance(event, dict):
            return EXIT_OK
        hook = event.get("hook_event_name")
        if hook not in HOOK_EVENTS or (codex and hook != "PermissionRequest"):
            return EXIT_OK
        s = resolve(args, env)
        if not s["topic"]:
            hook_log(env, "no topic: run `ntf topic new --save` or set NTF_TOPIC")
            return EXIT_OK
        topic = check_topic(s["topic"])
        client = Client(s["server"], s["token"], s["user"], protect=[topic])
        client.ledger_file = s["ledger_path"]
        configure_encryption(client, s, topic)
        if not codex and hook == "PermissionRequest" and event.get("tool_name") == "AskUserQuestion":
            # Claude asking you something is not a permission: no Approve. One question with one choice gets its
            # options as buttons where a phone answer can be trusted (ntf 0.9.0); anything else is one message with
            # the question, and the terminal stays the place to answer it.
            choices = claude_choices(event)
            trust_plain = getattr(args, "allow_unencrypted", False)
            if choices and (getattr(client, "topic_password", None) or trust_plain):
                decision = hook_permission(event, client, topic, timeout=hook_timeout(args.timeout, codex),
                                           trust_plain=trust_plain, agent_name=s.get("agent_name"), env=env,
                                           choices=choices)
                if decision:
                    out.write(json.dumps(decision) + "\n")
                    out.flush()
            else:
                claude_ping(event, client, topic, agent_name=s.get("agent_name"))
        elif hook == "PermissionRequest":
            timeout = hook_timeout(args.timeout, codex)
            decision = hook_permission(event, client, topic, timeout=timeout, codex=codex,
                                       trust_plain=getattr(args, "allow_unencrypted", False),
                                       agent_name=s.get("agent_name"), env=env)
            if decision:
                out.write(json.dumps(decision) + "\n")
                out.flush()
        else:
            claude_ping(event, client, topic, on_stop=args.on_stop, agent_name=s.get("agent_name"))
    except Exception as e:  # noqa: BLE001 (a hook must never break Claude Code)
        safe = e if isinstance(e, NtfError) else type(e).__name__
        hook_log(env, f"{event.get('hook_event_name', '?') if isinstance(event, dict) else '?'}: {safe}")
    return EXIT_OK



# ---- install

def is_ntf_hook(command, agent="claude"):
    """Recognize the standalone ntf invocation for this host, preserving wrappers and compound commands."""
    if not isinstance(command, str) or "\n" in command or "\r" in command:
        return False
    if agent == "codex" and command.startswith("& '"):
        command = command[2:]  # PowerShell call operator on our quoted executable
    for posix in (True, False):  # preserve Windows paths on the second pass
        try:
            lexer = shlex.shlex(command, posix=posix, punctuation_chars=True)
            lexer.whitespace_split = True
            lexer.commenters = ""
            words = [word.strip("'\"") for word in lexer]
        except ValueError:
            continue
        if not words or any(word and all(ch in ";&|<>()" for ch in word) for word in words):
            continue
        basename = re.split(r"[\\/]", words[0])[-1].lower()
        if re.fullmatch(r"(?:pythonw?|pypy)(?:[0-9.]+)?(?:\.exe)?", basename) and len(words) > 1:
            if re.split(r"[\\/]", words[1])[-1] == "ntf_ai.py":
                words = words[1:]
                basename = "ntf_ai.py"
        if basename in ("ntf", "ntf-ai", "ntf.exe", "ntf-ai.exe", "ntf_ai.py") and words[1:3] == ["hook", agent]:
            return True
    return False


def ntf_program(argv0=None):
    """How settings.json should start this same ntf: the command it was run as (`ntf`, `ntf-ai`, or the single
    file), else this Python and this file, so a checkout never points Claude Code at an older installed copy."""
    argv0 = argv0 or sys.argv[0] or ""
    if os.path.basename(argv0).lower() in ("ntf", "ntf-ai", "ntf.exe", "ntf-ai.exe"):
        found = argv0 if os.sep in argv0 or (os.altsep and os.altsep in argv0) else shutil.which(argv0)
        if found:
            return [os.path.abspath(found)]
    return [sys.executable, os.path.abspath(__file__)]


def hook_command(program, timeout, trust_plain=False, on_stop=False, extra=(), agent="claude"):
    words = list(program) + ["hook", agent, "--timeout", str(timeout)]
    if trust_plain:
        words.append("--allow-unencrypted")
    if on_stop:
        words.append("--on-stop")
    words += list(extra)
    if agent == "codex" and os.name == "nt":
        # Codex uses PowerShell for native Windows environment hooks. Quote each argument literally.
        def literal(word):
            return "'" + re.sub(r"['\u2018-\u201b]", lambda m: "'" + m[0], word) + "'"
        return "& " + " ".join(literal(word) for word in words)
    return " ".join(shlex.quote(w) for w in words)


def hook_entries(command, timeout, on_stop=False, agent="claude"):
    """event -> (matcher, hook object) that `ntf hook install claude` keeps in settings.json."""
    if agent == "codex":
        return {"PermissionRequest": (None, dict(type="command", command=command, timeout=timeout + HOOK_MARGIN))}
    entries = {"PermissionRequest": ("*", dict(type="command", command=command, timeout=timeout)),
               "Notification": ("idle_prompt", dict(type="command", command=command, timeout=30))}
    if on_stop:
        entries["Stop"] = (None, dict(type="command", command=command, timeout=30))
    return entries


def merge_hooks(settings, entries=None, agent="claude"):
    """Settings with our hook entries put in (or, with entries None, taken out). Other hooks, their order and every
    other key stay as they are. Returns (new settings, [(event, action)]) with action added, updated or removed."""
    new = json.loads(json.dumps(settings))
    hooks = new.get("hooks", {})
    if not isinstance(hooks, dict):
        raise NtfError("hook configuration has a \"hooks\" value that is not an object; fix it by hand first", EXIT_USAGE)
    changes = []
    wanted = entries or {}
    for event in (("PermissionRequest",) if agent == "codex" else HOOK_EVENTS):
        groups = hooks.get(event, [])
        if not isinstance(groups, list):
            raise NtfError(f"hook configuration hooks.{event} is not a list; fix it by hand first", EXIT_USAGE)
        ours = []
        for gi, group in enumerate(groups):
            if not isinstance(group, dict) or not isinstance(group.get("hooks"), list):
                raise NtfError(f"fix hooks.{event}[{gi}]: expected a group with a hooks list", EXIT_USAGE)
            for hi, handler in enumerate(group["hooks"]):
                if not isinstance(handler, dict):
                    raise NtfError(f"fix hooks.{event}[{gi}].hooks[{hi}]: expected a hook object", EXIT_USAGE)
                if handler.get("type") == "command" and is_ntf_hook(handler.get("command"), agent):
                    ours.append((gi, hi))
        if event in wanted:
            matcher, handler = wanted[event]
            if len(ours) == 1:
                gi, hi = ours[0]
                if groups[gi].get("matcher") == matcher:
                    if groups[gi]["hooks"][hi] != handler:
                        groups[gi]["hooks"][hi] = handler
                        changes.append((event, "updated"))
                    continue
        elif not ours:
            continue

        for gi, hi in reversed(ours):
            del groups[gi]["hooks"][hi]
            if not groups[gi]["hooks"]:
                del groups[gi]
        if event in wanted:
            group = {"hooks": [handler]}
            if matcher is not None:
                group["matcher"] = matcher
            groups.append(group)
            changes.append((event, "updated" if ours else "added"))
        else:
            changes.append((event, "removed"))
        if groups:
            hooks[event] = groups
        else:
            hooks.pop(event, None)
    if hooks:
        new["hooks"] = hooks
    else:
        new.pop("hooks", None)
    return new, changes


def git_ignored(path):
    """False only when `path` sits in a git work tree that would track it. No git, or not a repository: True."""
    where = os.path.dirname(os.path.abspath(path))
    while where and not os.path.isdir(where) and os.path.dirname(where) != where:
        where = os.path.dirname(where)  # .claude/ may not exist yet
    try:
        r = subprocess.run(["git", "-C", where, "check-ignore", "-q", os.path.abspath(path)],
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return True
    return r.returncode != 1  # 0 ignored, 1 tracked if added, 128 not a repository


def hook_settings_path(args, env, cwd=None):
    if getattr(args, "settings", None):
        return os.path.abspath(os.path.expanduser(args.settings))
    if args.agent.lower() == "codex":
        base = (os.path.join(cwd or os.getcwd(), ".codex") if args.project else
                env.get("CODEX_HOME") or os.path.join(env.get("HOME") or os.path.expanduser("~"), ".codex"))
        return os.path.abspath(os.path.join(base, "hooks.json"))
    if getattr(args, "project", False):
        # settings.local.json, not settings.json: the hook line names the topic, and on a plain topic anyone who knows
        # it can read the question's Approve key. settings.json is usually committed; the local file is personal.
        return os.path.join(cwd or os.getcwd(), ".claude", "settings.local.json")
    home = env.get("HOME") or os.path.expanduser("~")
    base = env.get("CLAUDE_CONFIG_DIR") or os.path.join(home, ".claude")
    return os.path.join(base, "settings.json")


def hook_timeout(value, codex):
    if value is None:
        return CODEX_PHONE_TIMEOUT if codex else HOOK_TIMEOUT
    minimum = 1 if codex else HOOK_MIN_TIMEOUT
    if not minimum <= value <= 86400:
        raise NtfError(f"--timeout must be {minimum} to 86400 seconds", EXIT_USAGE)
    return value


def run_hook_install(args, stdin, out, env, program=None, cwd=None):
    agent = (args.agent or "").lower()
    remove = args.hook_command == "remove"
    if agent not in ("claude", "codex"):
        raise NtfError("choose claude or codex for the approval hook", EXIT_USAGE)
    codex = agent == "codex"
    if codex and (args.on_stop or args.allow_unencrypted):
        raise NtfError("--on-stop and --allow-unencrypted apply only to Claude Code. "
                       "Codex phone approval requires an encrypted topic.", EXIT_USAGE)
    path = hook_settings_path(args, env, cwd)
    try:
        with open(path, encoding="utf-8", newline="") as f:
            raw = f.read()
        settings = json.loads(raw) if codex or raw.strip() else {}
    except FileNotFoundError:
        raw, settings = None, {}
    except (OSError, ValueError) as e:
        raise NtfError(f"can't read {path} as JSON ({e}); fix it first, nothing was changed", EXIT_USAGE)
    if not isinstance(settings, dict):
        raise NtfError(f"{path} is not a JSON object; nothing was changed", EXIT_USAGE)
    timeout = hook_timeout(args.timeout, codex)
    extra = []
    for flag, attr in (("--server", "server"), ("--topic", "topic"), ("--password-file", "password_file"),
                       ("--password-env", "password_env"), ("--as", "agent_name")):
        value = getattr(args, attr, None)
        if value:
            extra += [flag, os.path.abspath(os.path.expanduser(value)) if attr == "password_file" else value]
    s = {} if remove else resolve(args, env)
    saved = saved_topic_password(s, s.get("topic"))  # read from the config wherever the agent starts
    if codex and s.get("topic_password") and not saved and not (getattr(args, "password_file", None) or getattr(args, "password_env", None)):
        # If Codex starts in another shell, missing the password must not publish the command in plaintext.
        extra += ["--password-env", "NTF_TOPIC_PASSWORD"]
    command = hook_command(program or ntf_program(), timeout, args.allow_unencrypted, args.on_stop, extra, agent)
    entries = None if remove else hook_entries(command, timeout, args.on_stop, agent)
    new, changes = merge_hooks(settings, entries, agent)
    title = f"ntf hook {args.hook_command} {agent}"
    out.write(f"{title} plan for {path}:\n")
    for event, action in changes:
        out.write(f"  {action:8} hooks.{event}\n")
    if not remove:
        encrypted = bool(s.get("topic_password") or saved)
        if codex:
            out.write(f"\nCodex will run:\n  {command}\n"
                      f"  Codex waits for the phone before showing its terminal prompt. The phone has {timeout} s. "
                      "Answer in terminal withdraws the question and opens the prompt now. "
                      "An unanswered question is withdrawn when the wait ends.\n"
                      "  An encrypted topic offers Approve and Deny. A plain topic offers Deny only, "
                      "plus Answer in terminal. To approve, set the same topic password in notif and where you "
                      "start Codex (NTF_TOPIC_PASSWORD or --password-file).\n"
                      "  Start a new Codex session and review and trust this command in /hooks.\n")
        else:
            out.write(f"\nClaude Code will run:\n  {command}\n"
                      f"  PermissionRequest (timeout {timeout} s): the phone gets what Claude wants to do, with "
                      + ("Approve and Deny" if encrypted or args.allow_unencrypted else "Deny") + "; the terminal "
                      "keeps working and whichever answers first wins.\n"
                      + ("  Claude's own question with one choice: its options are buttons on the phone, and a "
                         "written reply answers in your words.\n" if encrypted or args.allow_unencrypted else
                         "  Claude's own questions arrive as a message; answering them from the phone needs an "
                         "encrypted topic.\n")
                      + "  Notification idle_prompt: one short message when Claude Code waits for you.\n"
                      + ("  Stop: a message when Claude finishes a response.\n" if args.on_stop else ""))
        if not s.get("topic"):
            out.write("\nNo topic yet: run `ntf topic new --save` and `ntf link` first.\n")
        if not codex and encrypted:
            out.write("\nThe topic is encrypted here. Approving runs commands on this computer, so only an answer "
                      "that knows the question's random Approve key counts, and that key travels inside the "
                      "ciphertext. " + ("The password is saved in your ntf config.\n" if saved else
                      "Claude Code must see the same password: export it where you start `claude`, or "
                      "install with --password-file.\n"))
        elif args.allow_unencrypted:
            out.write("\nWarning: this topic is not encrypted and you chose --allow-unencrypted. Anyone who can read "
                      "the topic (anyone who knows its name, and the server) can see each command and approve it, "
                      "which runs it on this computer. Prefer an encrypted topic (NTF_TOPIC_PASSWORD).\n")
        elif not codex:
            out.write("\nThis topic is not encrypted, so the phone can deny but not approve: on a plain topic "
                      "anyone who knows its name, and the server, could read the question and approve it, which "
                      "would run commands on this computer. Set the same topic password in notif and here "
                      "(NTF_TOPIC_PASSWORD, or --password-file) and reinstall to approve from the phone, or accept "
                      "the risk with --allow-unencrypted.\n")
    if not remove and getattr(args, "project", False) and not git_ignored(path):
        out.write(f"\nNote: {path} is in a git repository and not ignored. The hook line names your topic, so add "
                  + (".codex/hooks.json" if codex else ".claude/settings.local.json") + " to .gitignore before you commit.\n")
    if not changes:
        out.write("Nothing to change.\n")
        return EXIT_OK
    if args.dry_run:
        out.write("\nDry run: nothing written.\n")
        return EXIT_OK
    if not args.yes:
        if stdin is None or not stdin.isatty():
            out.write("\nNot changed. Re-run with --yes to apply.\n")
            return EXIT_USAGE
        out.write("\nApply these changes? [y/N] ")
        out.flush()
        if stdin.readline().strip().lower() not in ("y", "yes"):
            out.write("Not changed.\n")
            return EXIT_OK
    text = json.dumps(new, indent=2, ensure_ascii=False) + "\n"
    if raw is not None and "\r\n" in raw:
        text = text.replace("\n", "\r\n")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".ntf-tmp"
    mode = os.stat(path).st_mode & 0o777 if raw is not None else 0o600
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    except FileExistsError:
        raise NtfError(f"another hook edit may be in progress. Retry after it finishes. "
                       f"If it was interrupted, remove {tmp} and retry.", EXIT_USAGE)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        # The user may have edited the file while the confirmation prompt was open.
        try:
            with open(path, encoding="utf-8", newline="") as f:
                current = f.read()
        except FileNotFoundError:
            current = None
        if current != raw:
            raise NtfError(f"{path} changed after the plan was shown. Re-run to review the new plan.", EXIT_USAGE)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise
    host = "Codex" if codex else "Claude Code"
    out.write(f"Done: {len(changes)} change(s). Start a new {host} session to load them.\n")
    if not remove:
        scope = " --settings " + shlex.quote(path) if args.settings else (" --project" if args.project else "")
        out.write(f"Remove later with `ntf hook remove {agent}{scope}`.\n")
    return EXIT_OK


def prog_name(argv0=None):
    name = os.path.basename(argv0 or sys.argv[0] or "ntf")
    return name if name in ("ntf", "ntf-ai") else "ntf"


EPILOG = """examples:
  {p} connect --as "Claude Code"          the person scans a code in notif; topic, password and key are saved (from ntf 0.10.0)
  {p} topic new --save                    make a long random topic and save it
  {p} link                                the link the person opens to subscribe (QR on a terminal)
  {p} send "Build finished"               notify the phone
  {p} send --attach shot.png "After the fix"
  {p} send --confirm "Backup failed"       wait until a device says it arrived (from ntf 0.9.0)
  {p} ask "Deploy to production?"         wait for Approve / Reject or a written reply
  {p} read --since 1h --no-agent --download ./inbox
  {p} status <request id> --json          read seen, answered, acked, dismissed, withdrawn or unknown
  {p} withdraw <request id>               delete the question; waiting ask exits 5
  {p} setup                               install the agent skill (asks first)
  {p} ack <request id> "Restarted"        a later note on an answered question (tagged agent,ack)
  {p} hook install codex                  Codex waits for your phone first (from ntf 0.7.3)
  {p} topic invite --to <topic> ntfy.sh/build-alerts   invite the person to another topic (from ntf 0.8.0)
  {p} hook install claude                 Claude Code permission prompts and questions on the phone (0.7.0)
  {p} mcp                                 stdio MCP server with notify, ask, read, ack, subscribe_link, status and withdraw tools
  MCP setup by agent: https://ntf-ai.app/docs/agents

ask exit codes: 0 answered, 3 rejected, 4 timed out, 5 withdrawn, 8 dismissed (0.6.0), 6 invalid plain answer,
     7 unauthenticated answer on an encrypted topic (0.4.1), 1 error, 2 usage.
From notif 1.33 and ntf 0.6.0: clearing a question from Waiting on you sends a receipt tagged agent,dis,re-<request id>
     ("Dismissed in notif", priority 1); ask stops waiting, removes the buttons and exits 8 (never an answer or
     approval), status reports dismissed. At --expires the app shows Expired on its own clock, with no message.
ask: the person taps a button or writes back (a message without the 'agent' tag); from notif 1.26 a reply typed
     on the question is tagged re-<request id>, and ask skips one tagged for another question. Once answered, ask
     acks (tag ack, a short note on the question's sequence; --no-ack turns it off); on a timeout it replaces the
     question with a copy that has no buttons and one line saying it stopped waiting.
From notif 1.42 and ntf 0.9.0: each device confirms that a question arrived. ask says so on stderr and adds devices and
     delivered_at to --json, as status does; send --confirm waits for the first device and exits 4 if none confirms in
     time (it was sent; don't resend). Older apps never confirm. Arrived is not seen, and never an answer.
From notif 1.32 and ntf 0.5.0: attach screenshots/files (--attach) instead of describing them; PNG/JPEG/GIF at most
     5 MB show in the banner (15 MB max, kept 3 h on ntf-ai.app; HEIC/WebP show in the app). read/ask --download saves
     HEIC with a JPEG copy on macOS (sips); MCP read and ask return images inline and flag ntfy's default file body.
From notif 1.27 and ntf 0.4.0: ask supports --button/--choice, --multi and --spec JSON (number, date, text, form or choice),
     --expires, --remind/--escalate, --strict and --no-wait. See ask --help. Names: --as / NTF_AGENT / agent_name;
     --avatar carries an https icon. Plain-topic identities and answers can be forged.
     Encryption: set NTF_TOPIC_PASSWORD (or --password-env VAR / --password-file PATH); --e2e-strict omits
     plaintext legacy button answers. No encrypted attachments. From 0.4.1 an answer is authenticated:true only
     when it decrypts, carries re-<request id> inside (notif 1.26+) and is not older than the question; strict waits for one.
     Plain output escapes control characters (\\xNN).
     From 0.4.2 a repeated ciphertext (replay) is skipped; attachments outside the ciphertext are dropped.
     From 0.7.1 a button answer on an encrypted topic needs the secret key inside the question (authenticated:true);
     a guessed one is ignored and the wait goes on. On a plain topic the topic name is the password.
     --json exits 7 on an unauthenticated answer too; under --no-reply a written reply never ends the wait.
settings: --server / NTF_SERVER (default {s}), --topic / NTF_TOPIC, --token / NTF_TOKEN,
          --user / NTF_USER (name:password); saved defaults in {c}.
install (from 0.4.0): pipx install ntf-ai | brew install legitimate-apps/tap/ntf-ai | curl -fsSL https://ntf-ai.app/ntf
Not the `ntfy` command: that is the ntfy project's own CLI. Guide: https://ntf-ai.app/docs/agents"""


class LeadParser(argparse.ArgumentParser):
    """Help that opens with the lead line, so an agent reading `--help` learns what this is first."""

    def format_help(self):
        quickstart = ("First message and answer (no account needed):\n"
                      "  ntf topic new --save\n  ntf link  # open on your phone and confirm Subscribe\n"
                      "  ntf send 'Hello'\n  ntf ask 'Did it arrive?'  # tap Approve; prints approve\n\n") if self.prog in ("ntf", "ntf-ai") else ""
        return LEAD + "\n\n" + quickstart + super().format_help()


def build_parser(prog="ntf"):
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--server", default=argparse.SUPPRESS, help=f"ntfy server URL (default {DEFAULT_SERVER})")
    common.add_argument("--topic", "-t", default=argparse.SUPPRESS, help="topic name (keep this channel address private)")
    common.add_argument("--token", default=argparse.SUPPRESS, help="access token for servers that need auth")
    common.add_argument("--user", default=argparse.SUPPRESS, help="name:password for servers that need auth")
    common.add_argument("--as", dest="agent_name", default=argparse.SUPPRESS, help="agent display name (1-32 characters); NTF_AGENT or config agent_name")
    common.add_argument("--avatar", default=argparse.SUPPRESS, help="https picture URL carried as ntfy icon")
    passwords = common.add_mutually_exclusive_group()
    passwords.add_argument("--password-env", metavar="VAR", default=argparse.SUPPRESS,
                           help="read topic encryption password from VAR (default NTF_TOPIC_PASSWORD)")
    passwords.add_argument("--password-file", metavar="PATH", default=argparse.SUPPRESS,
                           help="read topic encryption password from a UTF-8 file")
    common.add_argument("--e2e-strict", action="store_true", default=argparse.SUPPRESS,
                        help="encrypted questions: omit legacy HTTP buttons; requires a topic password")
    common.add_argument("--json", action="store_true", default=argparse.SUPPRESS, help="machine-readable output")
    p = LeadParser(prog=prog, parents=[common],
                                epilog=EPILOG.format(p=prog, s=DEFAULT_SERVER, c=config_path()),
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--version", action="version", version=f"ntf-ai {VERSION}")
    sub = p.add_subparsers(dest="command", metavar="command", parser_class=LeadParser)

    def msg_opts(sp):
        sp.add_argument("--title", help="notification title")
        sp.add_argument("--priority", "-p", help="1-5 or min, low, default, high, max")
        sp.add_argument("--tags", action="append", help="comma-separated tags or emoji shortcodes (repeatable)")
        sp.add_argument("--markdown", action="store_true", help="render the message as Markdown")
        a = sp.add_mutually_exclusive_group()
        a.add_argument("--attach", "-a", metavar="FILE", help="upload a local file (screenshot, image, log)")
        a.add_argument("--attach-url", metavar="URL", help="attach a file by URL")
        sp.add_argument("--filename", help="name shown for the attachment")

    sub.add_parser("doctor", parents=[common], help="check notification setup without sending anything")
    sp = sub.add_parser("send", parents=[common], help="send a notification")
    sp.add_argument("message", nargs="*", help="message text (read from stdin when omitted)")
    msg_opts(sp)
    sp.add_argument("--click", help="URL to open when the notification is tapped")
    sp.add_argument("--no-agent-tag", action="store_true", help="don't tag the message 'agent'")
    sp.add_argument("--confirm", action="store_true",
                    help="wait until a device confirms that the message arrived; exit 4 if none does in time "
                         "(from ntf 0.9.0 and notif 1.42)")
    sp.add_argument("--timeout", type=float, default=DELIVERY_WAIT, metavar="SECONDS",
                    help=f"with --confirm: seconds to wait (default {DELIVERY_WAIT})")

    sp = sub.add_parser("ask", parents=[common], help="ask a question and wait for the answer",
                        epilog="exit codes: 0 answered, 3 rejected, 4 timed out, 5 withdrawn, 6 invalid, 7 unauthenticated, "
                               "8 dismissed (from notif 1.33 and ntf 0.6.0), 1 error, 2 usage")
    sp.add_argument("question", nargs="+")
    msg_opts(sp)
    sp.add_argument("--button", "-b", "--choice", action="append", metavar="LABEL[=ANSWER]",
                    help="repeat for 2-12 choices; up to 3 use legacy buttons (default Approve/Reject)")
    sp.add_argument("--multi", action="store_true", help="allow several choices; use --spec for selection bounds")
    sp.add_argument("--spec", metavar="JSON|@FILE",
                    help="question schema, e.g. '{\"kind\":\"number\",\"min\":1,\"max\":9}'; also date, text, form or choice")
    sp.add_argument("--expires", metavar="DUR", help="deadline, 60s to 7d; e.g. 2h (from notif 1.33 the buttons show Expired then)")
    sp.add_argument("--remind", metavar="DUR,DUR", help="up to 3 offsets, at least 5m apart; agent must keep running")
    sp.add_argument("--escalate", action="store_true", help="raise reminder priority by one, capped at 4; explicit 5 stays 5")
    sp.add_argument("--strict", action="store_true", help="keep waiting after an invalid answer (otherwise return valid:false)")
    sp.add_argument("--no-wait", action="store_true", help="publish and return pending; later use status (no background reminders)")
    sp.add_argument("--reject", action="append", metavar="ANSWER",
                    help="answer that means no, exit 3 (default: reject)")
    sp.add_argument("--no-reply", action="store_true", help="accept button answers only; tags the question no-reply (from notif 1.26 no reply box)")
    sp.add_argument("--no-ack", action="store_true", help="don't send the ack (tag ack) once answered; from notif 1.39, on a topic that has had acks, "
                                                  "the app shows an answer without one as not confirmed after a minute")
    sp.add_argument("--click", metavar="URL", help="URL to open when the question itself (not a button) is tapped; "
                                                   "notif opens http(s), mailto, tel and sms links; from 1.45 it asks "
                                                   "before opening another app's link")
    sp.add_argument("--timeout", type=float, default=600, help="seconds to wait (default 600)")
    sp.add_argument("--poll", type=float, metavar="SECONDS", help="poll at this interval instead of streaming")
    sp.add_argument("--download", metavar="DIR", help="save a photo or file attached to a written reply here")
    download_opts(sp)

    for command in ("status", "withdraw"):
        sp = sub.add_parser(command, parents=[common], help="read back a question" if command == "status" else "delete a question by sequence")
        sp.add_argument("request_id", help="question request id (sequence_id)")
        if command == "status":
            sp.add_argument("--wait", action="store_true", help="wait until answered, acked, dismissed, expired, settled or withdrawn")
            sp.add_argument("--timeout", type=float, default=600, help="seconds to wait (default 600)")
            sp.add_argument("--poll", type=float, default=2, help="poll interval in seconds (default 2)")

    sp = sub.add_parser("ack", parents=[common], help="confirm a question or update its note (tag ack)")
    sp.add_argument("request_id", help="the question's request id (its sequence_id; ask --json prints it)")
    sp.add_argument("note", nargs="*", help=f"short note (default {DEFAULT_ACK!r})")

    for name, help_text in (("read", "print messages on the topic and exit"),
                            ("listen", "print messages as they arrive")):
        sp = sub.add_parser(name, parents=[common], help=help_text)
        sp.add_argument("--since", help="all, latest, a duration (10m, 2h), a unix time or a message id"
                                        + (" (default all)" if name == "read" else " (default: new messages only)"))
        sp.add_argument("--no-agent", action="store_true", help="skip messages tagged 'agent' (yours)")
        sp.add_argument("--answers", action="store_true", help="also read the <topic>-answers topic")
        sp.add_argument("--download", metavar="DIR", help="download attachments into DIR and print their paths")
        download_opts(sp)
        if name == "listen":
            sp.add_argument("--count", type=int, help="exit after this many messages")
            sp.add_argument("--timeout", type=float, help="exit after this many seconds (exit 4 if none arrived)")

    sp = sub.add_parser("topic", parents=[common], help="topic helpers")
    tsub = sp.add_subparsers(dest="topic_command", metavar="{new,invite}")
    def invite_opts(tp):
        tp.add_argument("--name", help="display name for the topic, 1-40 characters")
        tp.add_argument("--note", help="a line or two about the topic, 1-200 characters")
        tp.add_argument("--icon", help="one emoji shown with the topic, like 🔔")
    tn = tsub.add_parser("new", parents=[common], help="make a long random topic")
    tn.add_argument("--save", action="store_true", help=f"save it (and --server) to {config_path()}")
    tn.add_argument("--invite", metavar="CARRYING_TOPIC",
                    help="also invite the person to the new topic with a message on this topic they already follow "
                         "(from ntf 0.8.0; Join in notif from notif 1.40)")
    invite_opts(tn)
    ti = tsub.add_parser("invite", parents=[common],
                         help="invite the person to a topic with a message on one they already follow",
                         description="Sends a topic invitation (topic-v1, from ntf 0.8.0) on the carrying topic. "
                         "From notif 1.40 the person taps Join in notif or Dismiss; older notif and stock ntfy apps "
                         "show the topic and server as text, plus Join and Dismiss buttons on a plain topic. The answer "
                         "is a message on the carrying topic tagged re-<request id>,ans with body join or dismiss "
                         "(priority 1). The invitation never carries a token, user or password.",
                         epilog="examples:\n  ntf topic invite --to my-topic ntfy.sh/build-alerts --name 'Build alerts' --icon 🔔\n"
                                "  ntf topic invite --to my-topic https://ntfy.example.com/deploys --note 'Deploys only'\n"
                                "  ntf topic invite deploys            a topic on your configured server, sent on your saved topic",
                         formatter_class=argparse.RawDescriptionHelpFormatter)
    ti.add_argument("target", metavar="TOPIC", help="server/topic, a topic URL, or a bare topic on the configured server")
    ti.add_argument("--to", metavar="CARRYING_TOPIC",
                    help="the topic the person already follows, on the configured server (default: your saved topic)")
    invite_opts(ti)

    sp = sub.add_parser("connect", parents=[common],
                        help="connect to the person's notif by a code they scan (from ntf 0.10.0 and notif 1.48)",
                        description="Shows a code the person scans in notif, and a link they can tap instead. notif then hands this computer their topic, "
                        "with its password and an agent key when it has them; ntf saves those in "
                        f"{config_path()} (readable by you only) and sends a hello. No secret is printed. "
                        "Run it on the computer the agent runs on, in the background with a 10-minute limit, so you can "
                        "show the person the link and a drawn code while it waits. Run it again if the code runs out. Exit 4: nobody scanned it in time.")
    sp.add_argument("--timeout", type=float, default=CONNECT_WAIT, help="seconds to wait for the scan (default %(default)s)")
    sp.add_argument("--no-open", action="store_true",
                    help="don't open the code on this computer's screen; draw it in the terminal")

    sp = sub.add_parser("link", parents=[common], help="the subscribe link (and a QR code)")
    q = sp.add_mutually_exclusive_group()
    q.add_argument("--qr", action="store_true", help="draw the QR code even when not on a terminal")
    q.add_argument("--no-qr", action="store_true", help="link only")
    sp.add_argument("--qr-png", metavar="FILE", help="also write the QR code as a PNG")

    sp = sub.add_parser("setup", parents=[common], help="install the agent skill / AGENTS.md block (asks first)",
                        description="Installs the ntf-ai skill into the agent skill folders that exist "
                        "(~/.claude/skills, ~/.codex/skills, ~/.agents/skills) and adds a marked block to the "
                        "AGENTS.md or CLAUDE.md files you name. Shows what it will write and asks first.")
    sp.add_argument("--agents-file", action="append", default=[], metavar="PATH",
                    help="AGENTS.md or CLAUDE.md to add the block to (repeatable)")
    sp.add_argument("--skill-dir", action="append", default=[], metavar="DIR",
                    help="skills folder to use instead of the detected ones (repeatable)")
    sp.add_argument("--no-skill", action="store_true", help="don't install the skill")
    sp.add_argument("--remove", action="store_true", help="undo: remove the skill and the blocks")
    sp.add_argument("--yes", "-y", action="store_true", help="don't ask")
    sp.add_argument("--dry-run", action="store_true", help="show the plan only")
    sp.add_argument("--force", action="store_true", help="replace a different skill named ntf-ai")

    sp = sub.add_parser("hook", parents=[common], help="approve Claude Code or Codex requests from your phone",
                        description="Run ntf hook install claude or ntf hook install codex to see the plan. "
                        "Claude Code offers the terminal and phone together. From ntf 0.7.3, Codex waits for "
                        "your phone first (default 5 minutes). Choose Answer in terminal to hand back immediately. "
                        "Codex phone approval requires an encrypted topic. Review and trust the command in /hooks "
                        "when you next start Codex. Remove with ntf hook remove AGENT.",
                        epilog="Guide: https://ntf-ai.app/docs/agents")
    hsub = sp.add_subparsers(dest="hook_command", metavar="{install,remove,claude,codex}", parser_class=LeadParser)
    for name, help_text in (("install", "add phone approvals (shows the plan and asks first)"),
                            ("remove", "take ntf's hooks out of the agent's settings"),
                            ("claude", "read a Claude Code hook event on stdin"),
                            ("codex", "read a Codex PermissionRequest event on stdin")):
        hp = hsub.add_parser(name, parents=[common], help=help_text)
        if name in ("install", "remove"):
            hp.add_argument("agent", type=str.lower, choices=("claude", "codex"))
            hp.add_argument("--project", action="store_true",
                            help="use this project's .claude/settings.local.json or .codex/hooks.json")
            hp.add_argument("--settings", metavar="PATH", help="another settings.json or hooks.json file")
            hp.add_argument("--yes", "-y", action="store_true", help="don't ask")
            hp.add_argument("--dry-run", action="store_true", help="show the plan only")
        hp.add_argument("--timeout", type=int, metavar="SECONDS",
                        help="Codex phone wait (1 to 86400 seconds, default 300), or Claude Code hook timeout "
                        "(60 to 86400 seconds, default 3600)")
        if name != "codex":
            hp.add_argument("--allow-unencrypted", action="store_true",
                            help="Claude Code only: anyone who can read the plain topic can approve and answer Claude's questions")
            hp.add_argument("--on-stop", action="store_true", help="Claude Code only: also notify on Stop")
        if name == "claude":
            hp.add_argument("--withdraw", metavar="REQUEST_ID", help=argparse.SUPPRESS)
            hp.add_argument("--withdraw-on-eof", action="store_true", help=argparse.SUPPRESS)
            hp.add_argument("--withdraw-delay", type=float, default=0.0, help=argparse.SUPPRESS)

    sp = sub.add_parser("mcp", parents=[common], help="run the stdio MCP server (notify, ask, read, ack, subscribe_link, status, withdraw)",
                        epilog="MCP setup by agent: https://ntf-ai.app/docs/agents")
    sp.add_argument("--poll", type=float, metavar="SECONDS", help="poll instead of streaming while waiting")

    sub.add_parser("skill", parents=[common], help="print the agent skill (SKILL.md)")
    sub.add_parser("snippet", parents=[common], help="print the AGENTS.md snippet")
    return p


def message_text(parts, stdin):
    if parts:
        return " ".join(parts)
    if stdin is not None and not stdin.isatty():
        text = stdin.read()
        if text.strip():
            return text.rstrip("\n")
    raise NtfError("no message: pass it as an argument or pipe it on stdin", EXIT_USAGE)


def dismissal_target(m):
    """The question a dismissed receipt (notif 1.33: tags agent, dis, re-<id>) names, or None."""
    tags = m.get("tags") or []
    return reply_target(m) if AGENT_TAG in tags and DISMISS_TAG in tags else None


def print_message(m, as_json, out, path=None, info=None):
    default_body = is_default_body(m)
    dismissed = dismissal_target(m)
    if as_json:
        if path:
            m = dict(m, downloaded=path)
        if info:
            m = dict(m, **{k: v for k, v in info.items() if k != "downloaded"})
        if default_body:
            m = dict(m, default_body=True)
        target = reply_target(m) if AGENT_TAG not in (m.get("tags") or []) else None
        if target:
            m = dict(m, reply_to=target)
        if dismissed:
            m = dict(m, dismissed=dismissed)
        out.write(json.dumps(m, ensure_ascii=False) + "\n")
        return
    when = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(m.get("time", 0)))
    tags = [str(t) for t in m.get("tags") or []]
    head = f"[{when}] {m.get('topic', '')}" + (f" ({','.join(tags)})" if tags else "")
    if m.get("title"):
        head += f" {m['title']}:"
    out.write(safe_text(f"{head} {m.get('message', '')}") + "\n")
    if default_body:
        out.write("  (no text: that line is ntfy's default for a file sent without a message)\n")
    if dismissed:
        out.write(safe_text(f"  (notif receipt: the person dismissed question {dismissed} from Waiting on you; "
                            "not an answer)") + "\n")
    att = m.get("attachment")
    if att:
        out.write(safe_text(f"  attachment: {path or att.get('url')}") + "\n")
        if info and info.get("downloaded_jpeg"):
            out.write(safe_text(f"  jpeg copy: {info['downloaded_jpeg']}") + "\n")
    out.flush()


def download_opts(sp):
    sp.add_argument("--allow-external-downloads", action="store_true",
                    help="with --download, also fetch attachments linked from other hosts (public addresses only)")
    sp.add_argument("--max-download-mb", type=float, default=DEFAULT_MAX_DOWNLOAD_MB, metavar="MB",
                    help=f"with --download, skip larger attachments (default {DEFAULT_MAX_DOWNLOAD_MB})")


def _download(client, m, folder, args=None):
    """Download a message's attachment; a refused or failed download is reported and skipped, not fatal."""
    att = m.get("attachment") or {}
    if not (folder and att.get("url")):
        return None
    try:
        return client.download(att["url"], folder, att.get("name") or m.get("id"),
                               allow_external=getattr(args, "allow_external_downloads", False),
                               max_bytes=int(getattr(args, "max_download_mb", DEFAULT_MAX_DOWNLOAD_MB) * 1024 * 1024))
    except NtfError as e:
        sys.stderr.write(f"attachment of message {m.get('id')} not downloaded: {client._safe(e)}\n")
        return None


def doctor_login(args, env, settings):
    for key in ("token", "user"):  # Client prefers a bearer token even over an explicit --user
        if settings[key]:
            if getattr(args, key, None):
                return f"--{key} flag"
            for prefix in ("NTF_", "NTF_AI_"):
                name = prefix + key.upper()
                if env.get(name):
                    return f"{name} environment variable"
            return f"{key} in config file"
    return "no login"


def doctor_auth_error(status, login):
    if status == 401:
        return f"HTTP 401 using {login}. Check the login or supply --token or --user."
    return f"HTTP 403 using {login}. Check this login's access to the server and topic."


def doctor_request_error(exc, login):
    # Never echo a response body, URL or exception text, even from a trusted server.
    status = getattr(exc, "status", None) or getattr(exc, "code", None)
    if isinstance(exc, NtfError) and status == EXIT_ERROR:
        match = re.search(r"\bHTTP (401|403)\b", str(exc))
        if match:
            status = int(match[1])
    if status in (401, 403):
        return doctor_auth_error(status, login)
    if isinstance(status, int) and 100 <= status <= 599:
        return f"HTTP {status}. Check the server address and service status."
    reason = getattr(exc, "reason", exc.__context__ or exc)
    reason = getattr(reason, "reason", reason)
    if isinstance(reason, socket.gaierror):
        return "DNS lookup failed. Check the server hostname and DNS connection."
    if any(word in str(reason).lower() for word in ("ssl", "tls", "certificate")):
        return "TLS failed. Check the server certificate and hostname."
    return "Network request failed. Check --server, DNS, TLS and your connection."


def doctor_server(args, env, settings, origin, report):
    topic = settings["topic"]
    login = doctor_login(args, env, settings)
    try:
        client = Client(settings["server"], settings["token"], settings["user"], timeout=5, protect=[topic])
    except NtfError:
        report("auth", "fail", f"Use name:password for the login from {login}.")
        return
    try:
        configure_encryption(client, settings, topic)
    except NtfError:
        report("e2e", "fail", "Set NTF_TOPIC_PASSWORD or pass --password-env or --password-file for this encrypted topic.")
    else:
        report("e2e", "pass", "Topic password available." if client.topic_password else "Plain topic. Encryption is optional.")
    # Redact even URL-encoded credentials and topic names, and omit the server path.
    report("server", "pass", origin if client._safe(origin) == origin else "Server URL valid (hidden)")
    for name, request in (("capabilities", client.capabilities),
                          ("poll", lambda: client.poll([topic], since="latest"))):
        try:
            result = request()
        except (NtfError, OSError, ValueError, http.client.HTTPException) as exc:
            report(name, "fail", doctor_request_error(exc, login))
        else:
            if name == "poll":
                report(name, "pass", f"Topic readable using {login}.")
            elif getattr(client, "capabilities_status", None) in (401, 403):
                report(name, "fail", doctor_auth_error(client.capabilities_status, login))
            elif result:
                report(name, "pass", "Server advertised capabilities.")
            else:
                report(name, "warn", "No capabilities returned. Check the poll below for access on stock ntfy.")


def doctor_settings(args, env, cfg, report):
    try:
        settings = resolve(args, env, cfg)
        server = settings["server"]
        parts = urllib.parse.urlsplit(server)
        if not parts.hostname or parts.username is not None or parts.port == 0 or any(c.isspace() for c in server):
            raise ValueError
    except PasswordSourceError:
        report("e2e", "fail", "Check --password-env or --password-file for a nonempty UTF-8 password.")
        return
    except (NtfError, ValueError):
        report("server", "fail", "Set --server to an HTTP or HTTPS URL without embedded credentials.")
        return
    topic = settings["topic"]
    try:
        check_topic(topic)
    except (NtfError, TypeError):
        report("topic", "fail", "Run ntf connect or pass --topic with a valid, non-reserved name (up to 56 characters).")
        return
    report("topic", "pass", "Topic name is valid.")
    topics = settings["topics"]
    if not isinstance(topics, dict) or not isinstance(topics.get(topic, {}), dict):
        report("e2e", "fail", "Fix the topics object and its topic entry in config.json.")
        return
    doctor_server(args, env, settings, f"{parts.scheme}://{parts.netloc}", report)


def doctor_hooks(env, report):
    for agent in ("claude", "codex"):
        found = False
        for project in (False, True):
            path = hook_settings_path(argparse.Namespace(agent=agent, project=project), env)
            scope = "project" if project else "user"
            try:
                with open(path, encoding="utf-8") as f:
                    data = json.load(f)
                # Preview removal in memory to recognize exactly what the installer manages.
                _, entries = merge_hooks(data, agent=agent)
            except FileNotFoundError:
                continue
            except (OSError, ValueError, AttributeError, NtfError, RecursionError):
                report(agent, "warn", f"Check the {scope} hook settings for unreadable or malformed JSON.")
                continue
            if entries:
                found = True
                report(agent, "pass", f"Installed ({scope}): " + ", ".join(event for event, _ in entries))
        if not found:
            report(agent, "warn", f"Optional hook absent. The user can run ntf hook install {agent}.")


def run_doctor(args, out, env, as_json):
    checks = []

    def report(name, status, message):
        checks.append(dict(name=name, status=status, message=message))

    path = config_path(env)
    try:
        mode = os.stat(path).st_mode
        cfg = load_config(path, strict=True)
        if any(cfg.get(k) is not None and not isinstance(cfg[k], str) for k in ("server", "topic", "token", "user")):
            raise ValueError
    except FileNotFoundError:
        report("config", "warn", "No config file. Use flags, environment variables or ntf connect.")
        cfg = {}
    except (OSError, NtfError, ValueError, RecursionError):
        report("config", "fail", "Fix config.json. Use a readable JSON object with text server, topic and login fields.")
        cfg = None
    else:
        report("config", "pass", "Config file is readable JSON.")
        if os.name != "nt":
            if mode & 0o7777 != 0o600:
                report("permissions", "warn", "Restrict the config file with chmod 600 on config.json.")
            else:
                report("permissions", "pass", "Config file mode is 0600.")
    if cfg is not None:
        doctor_settings(args, env, cfg, report)
    doctor_hooks(env, report)
    failure = next((c for c in checks if c["status"] == "fail"), None)
    summary = ("Notifications won't work yet. " + failure["message"] if failure else
               "Setup looks fine from this computer. To see whether a phone gets it: ntf send --confirm \"Test\"")
    if as_json:
        out.write(json.dumps(dict(ok=not failure, summary=summary, checks=checks)) + "\n")
    else:
        out.write(summary + "\n")
        for c in checks:
            out.write(f"{c['status']} {c['name']}: {c['message']}\n")
    return EXIT_ERROR if failure else EXIT_OK


def main(argv=None, stdin=None, stdout=None, env=None):
    argv = sys.argv[1:] if argv is None else argv
    stdin = sys.stdin if stdin is None else stdin
    out = stdout or sys.stdout
    env = os.environ if env is None else env
    prog = prog_name()
    parser = build_parser(prog)
    try:
        args = parser.parse_args(argv)
    except SystemExit as e:
        return e.code if isinstance(e.code, int) else EXIT_USAGE
    as_json = getattr(args, "json", False)
    try:
        return run(args, parser, stdin, out, env, as_json, prog)
    except NtfError as e:
        if as_json and getattr(args, "command", None) in ("ask", "send"):
            out.write(json.dumps({"status": "error", "error": str(e)}) + "\n")
        sys.stderr.write(safe_text(f"{prog}: {e}") + "\n")  # error text can quote the server
        return e.code
    except KeyboardInterrupt:
        return 130


def run(args, parser, stdin, out, env, as_json, prog):
    cmd = args.command
    if cmd is None:
        parser.print_help(out)
        return EXIT_OK
    if cmd == "doctor":
        return run_doctor(args, out, env, as_json)
    if cmd == "skill":
        out.write(skill_text())
        return EXIT_OK
    if cmd == "snippet":
        out.write(AGENTS_SNIPPET)
        return EXIT_OK
    if cmd == "hook":
        if args.hook_command in ("claude", "codex"):
            return run_hook(args, stdin, out, env)
        if args.hook_command in ("install", "remove"):
            return run_hook_install(args, stdin, out, env)
        parser.parse_args(["hook", "--help"])
        return EXIT_USAGE
    s = resolve(args, env)
    if cmd == "connect":
        return run_connect(args, s, out, env, as_json, prog)
    if cmd == "topic":
        if args.topic_command not in ("new", "invite"):
            raise NtfError("usage: ntf topic new [--save] [--invite CARRYING_TOPIC] | ntf topic invite [--to "
                           "CARRYING_TOPIC] TOPIC", EXIT_USAGE)
        details = dict(name=args.name, note=args.note, icon=args.icon)
        if args.topic_command == "invite":
            server, invited = invite_target(args.target, s["server"])
            res = run_invite(s, args.to or s["topic"], build_invite(server, invited, **details))
            out.write((json.dumps(res, ensure_ascii=False) if as_json else invite_line(res)) + "\n")
            return EXIT_OK
        if not args.invite and any(v is not None for v in details.values()):
            raise NtfError("--name, --note and --icon go with --invite CARRYING_TOPIC", EXIT_USAGE)
        topic = new_topic()
        inv = build_invite(s["server"], topic, **details) if args.invite else None  # refuse before saving or sending
        if inv:
            check_topic(args.invite, answers=False)
        saved = save_config({"topic": topic, "server": s["server"]}, config_path(env)) if args.save else None
        info = {"topic": topic, "url": topic_url(s["server"], topic),
                "answers_url": topic_url(s["server"], topic + ANSWERS_SUFFIX), "saved": saved}
        if inv:
            info["invitation"] = run_invite(s, args.invite, inv)
        if as_json:
            out.write(json.dumps(info, ensure_ascii=False) + "\n")
        else:
            out.write(topic + "\n")
            sys.stderr.write(f"subscribe link: {info['url']}\n" + (f"saved to {saved}\n" if saved else
                             f"use it with --topic {topic}, NTF_TOPIC, or save it with --save\n"))
            if inv:
                sys.stderr.write(invite_line(info["invitation"]) + "\n")
        return EXIT_OK
    if cmd == "setup":
        return run_setup(args, stdin, out, env)
    if cmd == "mcp":
        McpServer(s, poll_interval=args.poll).serve(stdin)
        return EXIT_OK
    if cmd in ("status", "withdraw"):
        entry = find_ask(args.request_id, path=s["ledger_path"])
        if entry and not getattr(args, "topic", None):
            s["topic"] = entry["topic"]
            if not getattr(args, "server", None):
                s["server"] = entry["server"]
    topic = check_topic(s["topic"], answers=cmd == "ask" or cmd == "send" and args.confirm)
    client = Client(s["server"], s["token"], s["user"], protect=[topic])
    client.ledger_file = s["ledger_path"]
    configure_encryption(client, s, topic, required=cmd == "status" and bool(entry and entry.get("e2e")))
    if cmd == "withdraw":
        res = withdraw_question(client, topic, args.request_id)
        out.write((json.dumps(res) if as_json else "withdrawn") + "\n")
        return EXIT_OK
    if cmd == "status":
        deadline = time.monotonic() + args.timeout
        while True:
            res = question_status(client, topic, args.request_id)
            if not args.wait or res["state"] not in ("pending", "seen") or time.monotonic() >= deadline:
                break
            time.sleep(min(max(.1,args.poll), max(0,deadline-time.monotonic())))
        out.write((json.dumps(res, ensure_ascii=False) if as_json else res["state"]) + "\n")
        return EXIT_OK
    if cmd == "link":
        url = topic_url(s["server"], topic)
        if as_json:
            out.write(json.dumps({"url": url}) + "\n")
        else:
            out.write(url + "\n")
        if args.qr_png:
            with open(args.qr_png, "wb") as f:
                f.write(qr_png(qr_matrix(url)))
            sys.stderr.write(f"QR code written to {args.qr_png}\n")
        if args.qr or (not args.no_qr and not as_json and out.isatty()):
            out.write(qr_terminal(qr_matrix(url)) + "\n")
        if not as_json:
            hosted = urllib.parse.urlsplit(s["server"]).hostname in SAME_SERVER_HOSTS
            sys.stderr.write("Open it on the iPhone or iPad with notif installed and confirm Subscribe"
                             + ("" if hosted else ", or in the app use + > Scan QR code") + ".\n")
        return EXIT_OK
    if cmd == "send":
        text = message_text(args.message, stdin)
        tags = parse_tags(args.tags)
        if not args.no_agent_tag:
            tags = [AGENT_TAG] + [t for t in tags if t != AGENT_TAG]
        if args.confirm:
            if args.no_agent_tag:
                raise NtfError("--confirm needs the agent tag: devices confirm agents' messages only", EXIT_USAGE)
            if not _number(args.timeout) or args.timeout < 0:
                raise NtfError("--timeout must be finite and nonnegative", EXIT_USAGE)
            tags = [t for t in tags if t != RECEIPT_TAG] + [RECEIPT_TAG]
        tags = agent_tags(tags, s.get("agent_name"))
        kw = dict(title=args.title, priority=parse_priority(args.priority), tags=tags, click=args.click,
                  markdown=args.markdown, filename=args.filename)
        if s.get("avatar"):
            kw["icon"] = check_avatar(s["avatar"])
        sent = (client.upload(topic, args.attach, text, **kw) if args.attach
                else client.publish(topic, text, attach_url=args.attach_url, **kw))
        note = banner_note(args.attach, args.filename) if args.attach else None
        if note:
            sys.stderr.write(safe_text(f"{prog}: note: {note}") + "\n")
        if not args.confirm:
            out.write((json.dumps(sent) if as_json else sent.get("id", "")) + "\n")
            return EXIT_OK
        if not as_json:
            out.write(sent.get("id", "") + "\n")  # it is sent, whatever the wait finds
            out.flush()
        failed = None
        try:
            got = wait_for_delivery(client, topic, sent, args.timeout)
        except NtfError as e:
            got, failed = Deliveries(topic, sent.get("id")), e
        if as_json:
            out.write(json.dumps(dict(sent, **got.fields())) + "\n")
        if failed:
            raise NtfError(f"sent, but can't read whether it arrived: {failed}", failed.code)
        if not got.marks:
            sys.stderr.write(f"{prog}: sent, but no device confirmed it within {args.timeout:g}s. It may still arrive. "
                             "Only notif 1.42 or later confirms, and the person can turn that off\n")
            return EXIT_TIMEOUT
        if not as_json:
            seconds = max(0, (got.first or 0) - (sent.get("time") or got.first or 0))
            sys.stderr.write(f"{prog}: arrived on {devices_text(len(got.marks))} in {seconds:.0f}s\n")
        return EXIT_OK
    if cmd == "ack":
        sent = send_ack(client, topic, args.request_id, " ".join(args.note))
        out.write((json.dumps(sent, ensure_ascii=False) if as_json else sent.get("id", "")) + "\n")
        return EXIT_OK
    if cmd == "ask":
        def on_delivery(devices, seconds):
            if devices:
                sys.stderr.write(f"{prog}: the question arrived on the person's device in {seconds:.0f}s\n")
            else:
                sys.stderr.write(f"{prog}: no device has confirmed the question after {seconds:.0f}s, though one did for "
                                 "an earlier question here; it may not have arrived. Still waiting\n")
            sys.stderr.flush()

        res = ask(client, topic, " ".join(args.question), title=args.title, buttons=parse_buttons(args.button),
                  accept_reply=not args.no_reply, timeout=args.timeout, reject_answers=args.reject,
                  priority=parse_priority(args.priority), tags=parse_tags(args.tags), attach=args.attach,
                  attach_url=args.attach_url, markdown=args.markdown, poll_interval=args.poll, ack=not args.no_ack,
                  schema=schema_from_args(args), strict=args.strict, remind=args.remind, escalate=args.escalate,
                  agent_name=s.get("agent_name"), avatar=s.get("avatar"), wait=not args.no_wait, click=args.click,
                  on_delivery=None if as_json else on_delivery)
        note = banner_note(args.attach, args.filename) if args.attach else None
        if note:
            sys.stderr.write(safe_text(f"{prog}: note: {note}") + "\n")
        if res.get("attachment") and args.download:
            res["downloaded"] = _download(client, {"attachment": res["attachment"], "id": res["message_id"]},
                                          args.download, args)
            if res["downloaded"]:
                res.update(saved_info(res["downloaded"], res["attachment"]))
        if as_json:
            out.write(json.dumps(res, ensure_ascii=False) + "\n")
        elif res["status"] == "timeout":
            arrived = f"it arrived on {devices_text(res['devices'])}; " if res["devices"] else ""
            sys.stderr.write(f"no answer within {args.timeout:g}s; {arrived}not an approval\n")
        elif res["status"] == "pending":
            out.write(res["request_id"] + "\n")
        elif res["status"] == "withdrawn":
            sys.stderr.write("question withdrawn; stopped waiting\n")
        elif res["status"] == "dismissed":
            sys.stderr.write("the person dismissed the question in notif (cleared it from Waiting on you); stopped "
                             "waiting. A dismissal is not an answer and not an approval\n")
        elif "answer" in res:
            out.write(safe_text(answer_text(res)) + "\n")
            if fallback_note(res):
                sys.stderr.write(safe_text("ntf: " + fallback_note(res)) + "\n")
            if res.get("downloaded"):
                out.write(safe_text(res["downloaded"]) + "\n")
            if res.get("downloaded_jpeg"):
                out.write(safe_text(res["downloaded_jpeg"]) + "\n")
            if res.get("default_body"):
                sys.stderr.write(f"{prog}: the reply is a file with no text; that line is ntfy's default body, "
                                 "not the person's words\n")
        # From 0.7.1 --json exits 7 too (the JSON above still says authenticated:false), so `ntf ask --json ... &&`
        # never runs on an answer anyone who knows the topic could have sent.
        unauthenticated = unauthenticated_answer(client, res)
        if res.get("valid") is False and not as_json:
            sys.stderr.write("invalid answer for the question schema; raw answer returned (use --strict to keep waiting)\n")
            if not unauthenticated:
                return EXIT_INVALID
        if unauthenticated:
            sys.stderr.write("ntf: unauthenticated answer: it is not encrypted with the topic password and tagged for this "
                             "question (a plaintext button, a compose-sheet reply or an older message), so anyone who "
                             "knows the topic could have sent it; use --e2e-strict to wait for an authenticated one\n")
            return EXIT_UNAUTHENTICATED
        return {"answered": EXIT_OK, "rejected": EXIT_REJECTED, "timeout": EXIT_TIMEOUT, "pending": EXIT_OK, "withdrawn": EXIT_WITHDRAWN,
                "dismissed": EXIT_DISMISSED}[res["status"]]
    if cmd in ("read", "listen"):
        topics = [topic] + ([topic + ANSWERS_SUFFIX] if args.answers else [])
        keep = lambda m: m.get("event") == "message" and not is_delivery(m) and \
            not (args.no_agent and AGENT_TAG in (m.get("tags") or []))
        if cmd == "read":
            for m in client.poll(topics, parse_since(args.since)):
                m, authenticated = client.decode_answer(m)
                if m is not None and keep(m):
                    m = dict(m, authenticated=authenticated)
                    path = _download(client, m, args.download, args)
                    print_message(m, as_json, out, path, saved_info(path, m.get("attachment")) if path else None)
            report_undecryptable(client)
            return EXIT_OK
        try:
            return run_listen(client, topics, args, keep, as_json, out)
        finally:
            report_undecryptable(client)
    raise NtfError(f"unknown command {cmd}", EXIT_USAGE)


def run_invite(s, carrying, inv):
    """Send inv on the carrying topic (configured server, token and topic password)."""
    if not carrying:
        raise NtfError("no carrying topic: pass --to TOPIC (one the person already follows), set NTF_TOPIC, or "
                       "run `ntf topic new --save` once", EXIT_USAGE)
    carrying = check_topic(carrying, answers=False)
    client = Client(s["server"], s["token"], s["user"], protect=[carrying])
    configure_encryption(client, s, carrying)
    return send_invite(client, carrying, inv)


def report_undecryptable(client):
    if client.undecryptable:
        sys.stderr.write(f"ntf: skipped {client.undecryptable} undecryptable message(s); check the topic password\n")


def run_listen(client, topics, args, keep, as_json, out):
    since = parse_since(args.since) if args.since else None
    deadline = time.monotonic() + args.timeout if args.timeout else None
    seen, count, backoff = set(), 0, 1
    while True:
        end = deadline if deadline else time.monotonic() + 300.0
        if end - time.monotonic() <= 0:
            return EXIT_OK if count else EXIT_TIMEOUT
        try:
            for m in client.stream(topics, since, end):
                if m.get("event") != "message" or m.get("id") in seen:
                    continue
                seen.add(m["id"])
                since = m["id"]
                m, authenticated = client.decode_answer(m)
                if m is not None and keep(m):
                    m = dict(m, authenticated=authenticated)
                    path = _download(client, m, args.download, args)
                    print_message(m, as_json, out, path, saved_info(path, m.get("attachment")) if path else None)
                    count += 1
                    if args.count and count >= args.count:
                        return EXIT_OK
            backoff = 1
        except (socket.timeout, TimeoutError):
            pass
        except NtfError as e:
            if getattr(e, "status", None) in (400, 401, 403, 404):
                raise
            sys.stderr.write(f"ntf: {e}; retrying in {backoff}s\n")
            time.sleep(backoff)
            backoff = min(backoff * 2, 30)


def run_setup(args, stdin, out, env):
    home = env.get("HOME") or os.path.expanduser("~")
    targets = [] if args.no_skill else ([os.path.expanduser(d) for d in args.skill_dir] or skill_dirs(home))
    if not targets and not args.agents_file:
        out.write("Nothing to do: no agent skill folder found (~/.claude/skills, ~/.codex/skills, ~/.agents/skills)."
                  "\nName one with --skill-dir DIR, or a file with --agents-file AGENTS.md.\n")
        return EXIT_OK
    plan = plan_setup(home, targets, args.agents_file, remove=args.remove, force=args.force)
    changes = [p for p in plan if p[0] != "skip"]
    out.write(("ntf setup --remove" if args.remove else "ntf setup") + " plan:\n")
    for action, path, content, note in plan:
        out.write(f"  {action:6} {path}  ({note})\n")
    skill_shown = False
    for action, path, content, note in changes:
        if action != "write":
            continue
        if path.endswith(os.sep + "SKILL.md"):
            if not skill_shown:
                out.write(f"\n--- each SKILL.md above will contain:\n{content}")
                skill_shown = True
        elif not args.remove:
            out.write(f"\n--- {path} gets this block (the rest of the file is kept as is):\n{block_text()}")
    if not changes:
        out.write("Nothing to change.\n")
        return EXIT_OK
    if args.dry_run:
        out.write("\nDry run: nothing written.\n")
        return EXIT_OK
    if not args.yes:
        if stdin is None or not stdin.isatty():
            out.write("\nNot changed. Re-run with --yes to apply.\n")
            return EXIT_USAGE
        out.write("\nApply these changes? [y/N] ")
        out.flush()
        if stdin.readline().strip().lower() not in ("y", "yes"):
            out.write("Not changed.\n")
            return EXIT_OK
    apply_plan(changes)
    out.write(f"Done: {len(changes)} change(s).\n")
    return EXIT_OK


if __name__ == "__main__":
    sys.exit(main())
