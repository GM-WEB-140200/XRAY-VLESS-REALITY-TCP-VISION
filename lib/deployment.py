#!/usr/bin/env python3
"""Pure-Python build/validation helpers for the RU WARP MASQUE cascade.

No network access is performed here. Secrets are read from files or stdin and
never written to stdout except as explicit JSON output/build files.
"""
from __future__ import annotations

import argparse
import base64
import ipaddress
import json
import os
import re
import secrets
import sys
import uuid
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlsplit

INBOUND_TAG = "vless-reality-in"
WARP_TAG = "warp-out"
CASCADE_TAG = "cascade-admin"
WARP_RULE_TAG = "xray-reality-menu-warp"
REQUIRED_OUTBOUND_TAGS = {"direct", "block", WARP_TAG, CASCADE_TAG}
RULE_DOMAIN_RU = [
    "ext:geosite.dat:ru-available-only-inside",
    r"regexp:.*\.ru$",
    r"regexp:.*\.su$",
    r"regexp:.*\.xn--p1ai$",
]
MASK_DOMAIN = "geosite:category-ads-all"
MASK_IP = "ext:geoip.dat:ru"

VALID_FINGERPRINTS = {
    "chrome", "firefox", "safari", "ios", "android", "edge", "360", "qq",
    "random", "randomized", "randomizednoalpn",
    "hellofirefox_148", "hellochrome_131", "hellochrome_133",
    "hellochrome_155", "hellosafari_26_3",
    "hellogolang", "hellorandomized", "hellorandomizedalpn",
    "hellorandomizednoalpn", "hellofirefox_auto", "hellofirefox_55",
    "hellofirefox_56", "hellofirefox_63", "hellofirefox_65",
    "hellofirefox_99", "hellofirefox_102", "hellofirefox_105",
    "hellofirefox_120", "hellochrome_auto", "hellochrome_58",
    "hellochrome_62", "hellochrome_70", "hellochrome_72",
    "hellochrome_83", "hellochrome_87", "hellochrome_96",
    "hellochrome_100", "hellochrome_102", "hellochrome_106_shuffle",
    "hellochrome_120", "hellochrome_100_psk", "hellochrome_112_psk_shuf",
    "hellochrome_114_padding_psk_shuf", "hellochrome_115_pq",
    "hellochrome_115_pq_psk", "hellochrome_120_pq", "helloios_auto",
    "helloios_11_1", "helloios_12_1", "helloios_13", "helloios_14",
    "helloandroid_11_okhttp", "helloedge_85", "helloedge_106",
    "helloedge_auto", "hellosafari_16_0", "hellosafari_auto",
    "hello360_auto", "hello360_7_5", "hello360_11_0", "helloqq_auto",
    "helloqq_11_1",
}

VPN_PANEL_PATHS = (
    "/usr/local/x-ui", "/opt/3x-ui", "/opt/marzban", "/opt/hiddify-config",
    "/etc/wireguard", "/etc/sing-box", "/etc/v2ray", "/usr/local/etc/v2ray",
)


class LinkError(ValueError):
    pass


def valid_fingerprint(value: str) -> bool:
    return value in VALID_FINGERPRINTS


def normalize_fingerprint(value: str) -> str:
    return value.strip().lower()


def valid_dns_name(value: str) -> bool:
    if not value or len(value) > 253 or value.endswith("."):
        return False
    labels = value.split(".")
    if len(labels) < 2:
        return False
    return all(re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", label) for label in labels)


def normalize_endpoint(value: str) -> str:
    value = value.strip()
    if value.startswith("[") and value.endswith("]"):
        value = value[1:-1]
    try:
        return str(ipaddress.ip_address(value))
    except ValueError:
        pass
    lowered = value.rstrip(".").lower()
    if not valid_dns_name(lowered):
        raise ValueError("endpoint must be an IP address or DNS name")
    return lowered


def normalize_host(value: str) -> str:
    value = value.strip()
    if value.startswith("[") and value.endswith("]"):
        value = value[1:-1]
    try:
        return str(ipaddress.ip_address(value))
    except ValueError:
        pass
    lowered = value.rstrip(".").lower()
    if not valid_dns_name(lowered):
        raise ValueError("upstream address must be an IP address or DNS name")
    return lowered


def valid_short_id(value: str) -> bool:
    return bool(re.fullmatch(r"(?:[0-9a-fA-F]{2}){0,8}", value))


def parse_vless_link(raw: str) -> dict:
    """Parse a VLESS REALITY TCP Vision share link without echoing secrets."""
    raw = raw.strip()
    try:
        u = urlsplit(raw)
        hostname = u.hostname
        port = u.port
    except ValueError as exc:
        raise LinkError("некорректный адрес или порт в ссылке") from exc
    if u.scheme != "vless" or not u.username or not hostname or port is None:
        raise LinkError("нужны схема vless, UUID, адрес и порт")
    if u.password is not None:
        raise LinkError("неожиданный пароль в URI")
    q = parse_qs(u.query, keep_blank_values=True)
    get = lambda key, default="": q.get(key, [default])[0]
    if get("security") != "reality":
        raise LinkError("поддерживается только security=reality")
    if get("type", "tcp").lower() != "tcp":
        raise LinkError("поддерживается только type=tcp")
    encryption = get("encryption", "none").lower()
    if encryption not in ("", "none"):
        raise LinkError("encryption должен быть none")
    flow = get("flow") or "xtls-rprx-vision"
    if flow != "xtls-rprx-vision":
        raise LinkError("для TCP нужен flow=xtls-rprx-vision")
    password = get("pbk") or get("password") or get("publicKey")
    sni = get("sni").strip().lower().rstrip(".")
    fp = normalize_fingerprint(get("fp"))
    sid = get("sid")
    if not password or not re.fullmatch(r"[A-Za-z0-9_-]{43}", password):
        raise LinkError("некорректный или отсутствующий pbk")
    if not valid_dns_name(sni):
        raise LinkError("некорректный sni")
    if not valid_fingerprint(fp):
        raise LinkError("неподдерживаемый fp")
    if not valid_short_id(sid):
        raise LinkError("shortId должен быть hex-строкой длиной до 16 символов")
    user_id = unquote(u.username)
    try:
        normalized_id = str(uuid.UUID(user_id))
    except ValueError as exc:
        raise LinkError("некорректный VLESS UUID") from exc
    try:
        address = normalize_host(hostname)
    except ValueError as exc:
        raise LinkError("некорректный адрес upstream") from exc
    if not 1 <= port <= 65535:
        raise LinkError("порт upstream вне диапазона")
    return {
        "tag": CASCADE_TAG,
        "address": address,
        "port": port,
        "id": normalized_id,
        "flow": flow,
        "serverName": sni,
        "fingerprint": fp,
        "password": password,
        "shortId": sid,
        "encryption": "none",
    }


def load_json(path: str) -> dict:
    with open(path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict):
        raise ValueError(f"{path}: expected JSON object")
    return data


def write_json_private(path: str, data: dict) -> None:
    path_obj = Path(path)
    tmp = path_obj.with_name(path_obj.name + ".tmp.%d" % os.getpid())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(data, handle, indent=2, ensure_ascii=False)
            handle.write("\n")
        os.replace(tmp, path_obj)
    finally:
        try:
            tmp.unlink()
        except FileNotFoundError:
            pass


def build_masque_outbound(reg: dict) -> dict:
    if not isinstance(reg, dict):
        raise ValueError("WARP registration must be an object")
    endpoint = reg.get("endpoint_host")
    try:
        ipaddress.IPv4Address(endpoint)
    except Exception as exc:
        raise ValueError("WARP endpoint_host must be an IPv4 address") from exc
    port = reg.get("endpoint_port", 443)
    if not isinstance(port, int) or port != 443:
        raise ValueError("WARP endpoint_port must be 443")
    private_key = reg.get("private_key_pem", "")
    public_key = reg.get("public_key_pem", "")
    addresses = reg.get("addresses")
    sni = reg.get("tls_server_name", "")
    if not isinstance(private_key, str) or "BEGIN PRIVATE KEY" not in private_key:
        raise ValueError("WARP registration has no PEM private key")
    if not isinstance(public_key, str) or "BEGIN PUBLIC KEY" not in public_key:
        raise ValueError("WARP registration has no PEM peer public key")
    if not isinstance(addresses, list) or not addresses or not all(isinstance(a, str) and a for a in addresses):
        raise ValueError("WARP registration has no interface addresses")
    if not isinstance(sni, str) or not valid_dns_name(sni):
        raise ValueError("WARP registration has no valid TLS server name")
    return {
        "tag": WARP_TAG,
        "protocol": "masque",
        "settings": {
            "address": endpoint,
            "port": 443,
            "remoteDNS": ["1.1.1.1", "1.0.0.1"],
        },
        "streamSettings": {
            "network": "masque",
            "security": "tls",
            "tlsSettings": {
                "serverName": sni,
                "alpn": ["h2"],
            },
            "masqueSettings": {
                "warp": {
                    "privateKey": private_key,
                    "publicKey": public_key,
                    "address": addresses,
                }
            },
        },
    }


def build_cascade_outbound(upstream: dict, spider_x: str | None = None) -> dict:
    for key in ("address", "port", "id", "flow", "serverName", "fingerprint", "password", "shortId"):
        if key not in upstream:
            raise ValueError(f"upstream missing {key}")
    if not re.fullmatch(r"/[0-9a-fA-F]{6,32}", spider_x or ""):
        spider_x = "/" + secrets.token_hex(6)
    return {
        "tag": CASCADE_TAG,
        "protocol": "vless",
        "settings": {
            "address": upstream["address"],
            "port": int(upstream["port"]),
            "id": upstream["id"],
            "encryption": "none",
            "flow": "xtls-rprx-vision",
        },
        "streamSettings": {
            "network": "tcp",
            "security": "reality",
            "realitySettings": {
                "serverName": upstream["serverName"],
                "fingerprint": upstream["fingerprint"],
                "password": upstream["password"],
                "shortId": upstream["shortId"],
                "spiderX": spider_x,
            },
            "sockopt": {
                "dialerProxy": WARP_TAG,
                "domainStrategy": "ForceIPv4",
            },
        },
    }


def build_routing_rules() -> list:
    return [
        {
            "type": "field",
            "outboundTag": "direct",
            "domain": list(RULE_DOMAIN_RU),
        },
        {
            "type": "field",
            "outboundTag": "direct",
            "ip": [MASK_IP],
        },
        {
            "type": "field",
            "outboundTag": "block",
            "domain": [MASK_DOMAIN],
        },
        {
            "type": "field",
            "outboundTag": CASCADE_TAG,
            "network": "tcp,udp",
        },
    ]


def build_inbound(params: dict) -> dict:
    clients = params.get("clients") or []
    if not isinstance(clients, list) or not clients:
        raise ValueError("at least one client is required")
    state_clients = []
    for client in clients:
        state_clients.append({
            "id": client["uuid"],
            "email": client["name"],
            "flow": "xtls-rprx-vision",
        })
    short_ids = [client["short_id"] for client in clients]
    reality = {
        "show": False,
        "target": params["target"],
        "serverNames": [params["server_name"]],
        "privateKey": params["private_key"],
        "shortIds": short_ids,
    }
    if params.get("fallback_limited"):
        limits = params.get("fallback_limits") or {}
        if not isinstance(limits, dict) or "upload" not in limits or "download" not in limits:
            raise ValueError("fallback_limits with upload/download is required when fallback_limited=true")
        reality["limitFallbackUpload"] = limits["upload"]
        reality["limitFallbackDownload"] = limits["download"]
    return {
        "tag": INBOUND_TAG,
        "listen": "0.0.0.0",
        "port": 443,
        "protocol": "vless",
        "settings": {
            "clients": state_clients,
            "decryption": "none",
        },
        "streamSettings": {
            "network": "tcp",
            "security": "reality",
            "realitySettings": reality,
        },
        "sniffing": {
            "enabled": True,
            "destOverride": ["http", "tls", "quic"],
            "routeOnly": True,
        },
    }


def build_xray_config(params: dict, warp_reg: dict, upstream: dict) -> dict:
    return {
        "log": {"loglevel": "warning"},
        "inbounds": [build_inbound(params)],
        "outbounds": [
            {"protocol": "freedom", "tag": "direct"},
            {"protocol": "blackhole", "tag": "block"},
            build_cascade_outbound(upstream),
            build_masque_outbound(warp_reg),
        ],
        "routing": {
            "domainStrategy": "IPIfNonMatch",
            "rules": build_routing_rules(),
        },
    }


def build_state(params: dict, fallback_limited: bool) -> dict:
    return {
        "version": 1,
        "endpoint": params["endpoint"],
        "target": params["target"],
        "server_name": params["server_name"],
        "public_key": params["public_key"],
        "fallback_limited": bool(fallback_limited),
        "clients": [
            {
                "name": client["name"],
                "uuid": client["uuid"],
                "short_id": client["short_id"],
                "spider_x": client["spider_x"],
                "fingerprint": client["fingerprint"],
            }
            for client in params["clients"]
        ],
    }


def _err(errors: list, message: str) -> None:
    errors.append(message)


def validate_deployment(config: dict, state: dict) -> list:
    errors: list[str] = []
    if not isinstance(config, dict) or not isinstance(state, dict):
        return ["config and state must be JSON objects"]

    # --- state ---
    if state.get("version") != 1:
        _err(errors, "state.json: version must be 1")
    for key in ("endpoint", "target", "server_name", "public_key"):
        if not isinstance(state.get(key), str) or not state.get(key):
            _err(errors, f"state.json: {key} missing")
    try:
        if state.get("endpoint") and normalize_endpoint(state["endpoint"]) != state["endpoint"]:
            _err(errors, "state.json: endpoint is not normalized")
    except ValueError:
        _err(errors, "state.json: endpoint is invalid")
    target = state.get("target", "")
    if not isinstance(target, str) or not target.endswith(":443"):
        _err(errors, "state.json: target must be domain:443")
    elif not valid_dns_name(target[:-4]):
        _err(errors, "state.json: target domain is invalid")
    sni = state.get("server_name", "")
    if not isinstance(sni, str) or not valid_dns_name(sni):
        _err(errors, "state.json: server_name is invalid")
    if not isinstance(state.get("public_key"), str) or not re.fullmatch(r"[A-Za-z0-9_-]{43}", state.get("public_key", "")):
        _err(errors, "state.json: public_key is invalid")
    if not isinstance(state.get("fallback_limited"), bool):
        _err(errors, "state.json: fallback_limited must be boolean")
    clients = state.get("clients")
    if not isinstance(clients, list) or not clients:
        _err(errors, "state.json: clients must be non-empty")
        clients = []
    state_names = set()
    state_uuids = set()
    state_sids = []
    for index, client in enumerate(clients):
        if not isinstance(client, dict):
            _err(errors, f"state.json: client[{index}] is not an object")
            continue
        name = client.get("name")
        if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9._-]{1,32}", name):
            _err(errors, f"state.json: client[{index}] has invalid name")
        elif name in state_names:
            _err(errors, f"state.json: duplicate client name {name}")
        else:
            state_names.add(name)
        try:
            uid = str(uuid.UUID(str(client.get("uuid", ""))))
            if uid in state_uuids:
                _err(errors, f"state.json: duplicate client UUID for {name}")
            state_uuids.add(uid)
        except ValueError:
            _err(errors, f"state.json: client {name} has invalid UUID")
        sid = client.get("short_id")
        if not isinstance(sid, str) or not valid_short_id(sid):
            _err(errors, f"state.json: client {name} has invalid short_id")
        else:
            state_sids.append(sid)
        if not isinstance(client.get("spider_x"), str) or not re.fullmatch(r"/[0-9a-fA-F]{6,32}", client.get("spider_x", "")):
            _err(errors, f"state.json: client {name} has invalid spider_x")
        fp = client.get("fingerprint")
        if not isinstance(fp, str) or not valid_fingerprint(normalize_fingerprint(fp)) or fp != normalize_fingerprint(fp):
            _err(errors, f"state.json: client {name} has invalid fingerprint")
        if client.get("warp") not in (None, False):
            _err(errors, f"state.json: client {name} has direct WARP enabled (bypass is forbidden)")

    # --- inbounds ---
    inbounds = config.get("inbounds")
    if not isinstance(inbounds, list) or len(inbounds) != 1:
        _err(errors, "config: exactly one inbound is required")
        inbound = {}
    else:
        inbound = inbounds[0]
    if inbound.get("tag") != INBOUND_TAG:
        _err(errors, f"config: inbound tag must be {INBOUND_TAG}")
    if inbound.get("protocol") != "vless":
        _err(errors, "config: inbound protocol must be vless")
    if inbound.get("listen") != "0.0.0.0" or inbound.get("port") != 443:
        _err(errors, "config: inbound must listen on 0.0.0.0:443")
    settings = inbound.get("settings") or {}
    if settings.get("decryption") != "none":
        _err(errors, "config: inbound decryption must be none")
    in_clients = settings.get("clients")
    if not isinstance(in_clients, list) or not in_clients:
        _err(errors, "config: inbound must contain clients")
        in_clients = []
    in_by_name = {}
    for client in in_clients:
        if not isinstance(client, dict):
            _err(errors, "config: inbound client is not an object")
            continue
        name = client.get("email")
        if client.get("flow") != "xtls-rprx-vision":
            _err(errors, f"config: inbound client {name} must use xtls-rprx-vision")
        if not isinstance(name, str) or name in in_by_name:
            _err(errors, "config: inbound client names must be unique")
        else:
            in_by_name[name] = client
    if set(in_by_name) != state_names:
        _err(errors, "config/state mismatch: inbound client names differ from state.json")
    for client in clients:
        if not isinstance(client, dict):
            continue
        name = client.get("name")
        in_client = in_by_name.get(name)
        if not in_client:
            continue
        if in_client.get("id") != client.get("uuid"):
            _err(errors, f"config/state mismatch: UUID for client {name}")
    stream = inbound.get("streamSettings") or {}
    if stream.get("network") != "tcp" or stream.get("security") != "reality":
        _err(errors, "config: inbound must use TCP + REALITY")
    reality = stream.get("realitySettings") or {}
    if reality.get("show") is not False:
        _err(errors, "config: realitySettings.show must be false")
    if reality.get("target") != target:
        _err(errors, "config/state mismatch: REALITY target")
    if reality.get("serverNames") != [sni]:
        _err(errors, "config/state mismatch: REALITY serverNames")
    if not isinstance(reality.get("privateKey"), str) or not reality.get("privateKey"):
        _err(errors, "config: REALITY privateKey missing")
    if sorted(reality.get("shortIds") or []) != sorted(state_sids) or len(reality.get("shortIds") or []) != len(set(reality.get("shortIds") or [])):
        _err(errors, "config/state mismatch: REALITY shortIds")
    limit_keys = ("limitFallbackUpload", "limitFallbackDownload")
    has_limits = any(reality.get(key) is not None for key in limit_keys)
    if has_limits and state.get("fallback_limited") is not True:
        _err(errors, "config has fallback limits but state.json says fallback_limited=false")
    if state.get("fallback_limited") is True and not all(reality.get(key) is not None for key in limit_keys):
        _err(errors, "config must contain limitFallbackUpload and limitFallbackDownload when state.json says fallback_limited=true")
    if has_limits:
        for key in limit_keys:
            val = reality.get(key)
            if not isinstance(val, dict) or set(val) != {"afterBytes", "bytesPerSec", "burstBytesPerSec"}:
                _err(errors, f"config: invalid {key}")
            else:
                nums = [val.get(k) for k in ("afterBytes", "bytesPerSec", "burstBytesPerSec")]
                if (not all(isinstance(n, int) and not isinstance(n, bool) and n > 0 for n in nums)
                        or nums[2] <= nums[1]):
                    _err(errors, f"config: invalid {key} numbers")

    # --- outbounds ---
    outbounds = config.get("outbounds")
    if not isinstance(outbounds, list):
        _err(errors, "config: outbounds must be a list")
        outbounds = []
    by_tag = {}
    for out in outbounds:
        if not isinstance(out, dict):
            _err(errors, "config: outbound is not an object")
            continue
        tag = out.get("tag")
        if not isinstance(tag, str) or not tag:
            _err(errors, "config: outbound without tag")
            continue
        if tag in by_tag:
            _err(errors, f"config: duplicate outbound tag {tag}")
        if "proxySettings" in out:
            _err(errors, f"config: outbound {tag} must not define root proxySettings")
        by_tag[tag] = out
    if set(by_tag) != REQUIRED_OUTBOUND_TAGS:
        _err(errors, "config: outbound tags must be exactly direct, block, warp-out, cascade-admin")
    if (by_tag.get("direct") or {}).get("protocol") != "freedom":
        _err(errors, "config: direct outbound must be freedom")
    if (by_tag.get("block") or {}).get("protocol") != "blackhole":
        _err(errors, "config: block outbound must be blackhole")

    warp = by_tag.get(WARP_TAG) or {}
    warp_proto = warp.get("protocol")
    if warp_proto == "masque":
        wsettings = warp.get("settings") or {}
        try:
            ipaddress.IPv4Address(wsettings.get("address"))
        except Exception:
            _err(errors, "config: warp-out address must be an IPv4 endpoint")
        if wsettings.get("port") != 443:
            _err(errors, "config: warp-out port must be 443")
        if not isinstance(wsettings.get("remoteDNS"), list) or not wsettings.get("remoteDNS"):
            _err(errors, "config: warp-out remoteDNS must be non-empty")
        wstream = warp.get("streamSettings") or {}
        if wstream.get("network") != "masque" or wstream.get("security") != "tls":
            _err(errors, "config: warp-out must be MASQUE over TLS")
        tls = wstream.get("tlsSettings") or {}
        if not isinstance(tls.get("serverName"), str) or not valid_dns_name(tls.get("serverName", "")):
            _err(errors, "config: warp-out TLS serverName missing")
        if tls.get("alpn") != ["h2"]:
            _err(errors, "config: warp-out TLS ALPN must be exactly ['h2']")
        for forbidden in ("allowInsecure", "insecure", "skipCertVerify"):
            if tls.get(forbidden) not in (None, False):
                _err(errors, f"config: TLS verification must not be disabled ({forbidden})")
        warp_cfg = (wstream.get("masqueSettings") or {}).get("warp") or {}
        if "BEGIN PRIVATE KEY" not in str(warp_cfg.get("privateKey", "")):
            _err(errors, "config: warp-out PEM private key missing")
        if "BEGIN PUBLIC KEY" not in str(warp_cfg.get("publicKey", "")):
            _err(errors, "config: warp-out PEM peer public key missing")
        if not isinstance(warp_cfg.get("address"), list) or not warp_cfg.get("address"):
            _err(errors, "config: warp-out interface addresses missing")
    elif warp_proto == "wireguard":
        # Optional manual fallback only; the installer never generates this.
        # It must stay userspace-only (no kernel TUN) and never be routed to directly.
        wsettings = warp.get("settings") or {}
        if wsettings.get("noKernelTun") is not True:
            _err(errors, "config: WireGuard fallback must set noKernelTun=true (userspace only)")
        if not isinstance(wsettings.get("secretKey"), str) or not wsettings.get("secretKey"):
            _err(errors, "config: WireGuard fallback secretKey missing")
        peers = wsettings.get("peers")
        if not isinstance(peers, list) or not peers:
            _err(errors, "config: WireGuard fallback peers missing")
        else:
            for peer in peers:
                if not isinstance(peer, dict) or not peer.get("publicKey") or not peer.get("endpoint"):
                    _err(errors, "config: WireGuard fallback peer needs publicKey and endpoint")
        reserved = wsettings.get("reserved")
        if reserved is not None:
            if (not isinstance(reserved, list) or len(reserved) != 3
                    or not all(isinstance(v, int) and not isinstance(v, bool) and 0 <= v <= 255 for v in reserved)):
                _err(errors, "config: WireGuard fallback reserved must be exactly three bytes (from client_id)")
        if not isinstance(wsettings.get("remoteDNS"), list) or not wsettings.get("remoteDNS"):
            _err(errors, "config: WireGuard fallback remoteDNS must be non-empty")
    else:
        _err(errors, "config: warp-out must use MASQUE (or optional userspace WireGuard fallback)")

    cascade = by_tag.get(CASCADE_TAG) or {}
    if cascade.get("protocol") != "vless":
        _err(errors, "config: cascade-admin must be VLESS")
    csettings = cascade.get("settings") or {}
    try:
        normalize_host(csettings.get("address", ""))
    except ValueError:
        _err(errors, "config: cascade-admin address invalid")
    if not isinstance(csettings.get("port"), int) or not 1 <= csettings.get("port", 0) <= 65535:
        _err(errors, "config: cascade-admin port invalid")
    try:
        uuid.UUID(str(csettings.get("id", "")))
    except ValueError:
        _err(errors, "config: cascade-admin UUID invalid")
    if csettings.get("encryption") != "none" or csettings.get("flow") != "xtls-rprx-vision":
        _err(errors, "config: cascade-admin must use encryption=none and xtls-rprx-vision")
    cstream = cascade.get("streamSettings") or {}
    if cstream.get("network") != "tcp" or cstream.get("security") != "reality":
        _err(errors, "config: cascade-admin must use TCP + REALITY")
    creality = cstream.get("realitySettings") or {}
    if not valid_dns_name(str(creality.get("serverName", ""))):
        _err(errors, "config: cascade-admin REALITY serverName invalid")
    if not valid_fingerprint(str(creality.get("fingerprint", ""))):
        _err(errors, "config: cascade-admin REALITY fingerprint invalid")
    if not isinstance(creality.get("password"), str) or not re.fullmatch(r"[A-Za-z0-9_-]{43}", creality.get("password", "")):
        _err(errors, "config: cascade-admin REALITY pbk invalid")
    if not valid_short_id(str(creality.get("shortId", ""))):
        _err(errors, "config: cascade-admin REALITY shortId invalid")
    csock = cstream.get("sockopt") or {}
    if csock.get("dialerProxy") != WARP_TAG:
        _err(errors, "config: cascade-admin must have sockopt.dialerProxy=warp-out (fail-closed)")
    if csock.get("domainStrategy") != "ForceIPv4":
        _err(errors, "config: cascade-admin sockopt.domainStrategy must be ForceIPv4")
    for forbidden in ("proxySettings", "dialerProxy"):
        if forbidden in csettings:
            _err(errors, "config: cascade-admin must not override dialerProxy in settings")

    # --- routing ---
    routing = config.get("routing") or {}
    if routing.get("domainStrategy") != "IPIfNonMatch":
        _err(errors, "config: routing.domainStrategy must be IPIfNonMatch")
    if "balancers" in routing and routing.get("balancers"):
        _err(errors, "config: routing balancers are forbidden")
    rules = routing.get("rules")
    if not isinstance(rules, list) or len(rules) != 4:
        _err(errors, "config: routing must contain exactly four fail-closed rules")
        rules = rules if isinstance(rules, list) else []
    for index, rule in enumerate(rules):
        if not isinstance(rule, dict):
            _err(errors, f"config: routing rule {index} is not an object")
            continue
        tag = rule.get("outboundTag")
        if tag not in ("direct", "block", CASCADE_TAG):
            _err(errors, f"config: routing rule {index} has forbidden outboundTag {tag!r}")
        if "balancerTag" in rule:
            _err(errors, f"config: routing rule {index} uses a balancer")
    if len(rules) == 4:
        r0, r1, r2, r3 = rules
        if not isinstance(r0, dict) or r0.get("outboundTag") != "direct" or r0.get("domain") != RULE_DOMAIN_RU:
            _err(errors, "config: first routing rule must send exactly the RU domains direct")
        if not isinstance(r1, dict) or r1.get("outboundTag") != "direct" or r1.get("ip") != [MASK_IP]:
            _err(errors, "config: second routing rule must send exactly the RU IP list direct")
        if not isinstance(r2, dict) or r2.get("outboundTag") != "block" or r2.get("domain") != [MASK_DOMAIN]:
            _err(errors, "config: third routing rule must block ads")
        if not isinstance(r3, dict) or r3.get("outboundTag") != CASCADE_TAG or r3.get("network") != "tcp,udp":
            _err(errors, "config: final rule must send all remaining TCP/UDP to cascade-admin")
        if isinstance(r3, dict):
            # Xray falls back to the first outbound (direct) if no rule matches,
            # so the catch-all must not carry any narrowing field at all.
            extra = sorted(set(r3) - {"type", "outboundTag", "network"})
            if extra:
                _err(errors, "config: final cascade rule must not be restricted by extra fields: " + ", ".join(extra))
    return errors


def make_params(args) -> dict:
    """Build a params object for build commands from CLI files."""
    params = load_json(args.params)
    return params


def cmd_parse_link(_args) -> int:
    raw = sys.stdin.read().strip()
    try:
        data = parse_vless_link(raw)
    except LinkError as exc:
        print("Ошибка разбора VLESS-ссылки: " + str(exc), file=sys.stderr)
        return 1
    print(json.dumps(data, ensure_ascii=False))
    return 0


def cmd_masque_outbound(args) -> int:
    try:
        reg = load_json(args.warp_reg)
        out = build_masque_outbound(reg)
    except Exception as exc:
        print("Не удалось собрать MASQUE outbound: " + str(exc), file=sys.stderr)
        return 1
    if args.out:
        write_json_private(args.out, out)
    else:
        print(json.dumps(out, ensure_ascii=False))
    return 0


def cmd_build(args) -> int:
    try:
        params = make_params(args)
        reg = load_json(args.warp_reg)
        upstream = load_json(args.upstream)
        fallback_limited = params.get("fallback_limited", False)
        if not isinstance(fallback_limited, bool):
            raise ValueError("fallback_limited must be boolean")
        config = build_xray_config(params, reg, upstream)
        state = build_state(params, fallback_limited)
        errors = validate_deployment(config, state)
        if errors:
            for error in errors:
                print("Ошибка конфигурации: " + error, file=sys.stderr)
            return 1
        write_json_private(args.config_out, config)
        write_json_private(args.state_out, state)
    except Exception as exc:
        print("Не удалось собрать конфигурацию: " + str(exc), file=sys.stderr)
        return 1
    return 0


def cmd_validate(args) -> int:
    try:
        config = load_json(args.config)
        state = load_json(args.state)
    except Exception as exc:
        print(f"FAIL: cannot read deployment files: {exc}", file=sys.stderr)
        return 1
    errors = validate_deployment(config, state)
    if errors:
        for error in errors:
            print("FAIL: " + error, file=sys.stderr)
        return 1
    print("PASS: deployment is fail-closed: RU direct, ads block, everything else via cascade-admin -> dialerProxy warp-out -> MASQUE")
    return 0


def cmd_replace_upstream(args) -> int:
    try:
        config = load_json(args.config_in)
        upstream = load_json(args.upstream)
        config["outbounds"] = [
            out for out in (config.get("outbounds") or [])
            if not (isinstance(out, dict) and out.get("tag") == CASCADE_TAG)
        ] + [build_cascade_outbound(upstream)]
        config["routing"] = {
            "domainStrategy": "IPIfNonMatch",
            "rules": build_routing_rules(),
        }
        # Fail before writing if the existing inbound/warp cannot support the cascade.
        state = load_json(args.state)
        errors = validate_deployment(config, state)
        if errors:
            for error in errors:
                print("Ошибка конфигурации: " + error, file=sys.stderr)
            return 1
        write_json_private(args.config_out, config)
    except Exception as exc:
        print("Не удалось обновить upstream: " + str(exc), file=sys.stderr)
        return 1
    return 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("parse-link", help="parse VLESS REALITY link from stdin")
    p.set_defaults(func=cmd_parse_link)

    p = sub.add_parser("masque-outbound", help="build warp-out JSON from MASQUE registration")
    p.add_argument("--warp-reg", required=True)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_masque_outbound)

    p = sub.add_parser("build", help="build Xray config and state from params")
    p.add_argument("--params", required=True)
    p.add_argument("--warp-reg", required=True)
    p.add_argument("--upstream", required=True)
    p.add_argument("--config-out", required=True)
    p.add_argument("--state-out", required=True)
    p.set_defaults(func=cmd_build)

    p = sub.add_parser("validate", help="validate deployed config/state fail-closed properties")
    p.add_argument("--config", required=True)
    p.add_argument("--state", required=True)
    p.set_defaults(func=cmd_validate)

    p = sub.add_parser("replace-upstream", help="replace cascade-admin upstream and reset routing rules")
    p.add_argument("--config-in", required=True)
    p.add_argument("--state", required=True)
    p.add_argument("--upstream", required=True)
    p.add_argument("--config-out", required=True)
    p.set_defaults(func=cmd_replace_upstream)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
