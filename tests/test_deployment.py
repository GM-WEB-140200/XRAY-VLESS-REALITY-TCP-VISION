#!/usr/bin/env python3
"""Unit tests for the fail-closed RU WARP MASQUE -> Germany deployment builder.

All keys, UUIDs and links below are synthetic test fixtures; no production
secrets are used and no network access is performed (except an optional local
`xray run -test` when XRAY_BIN is set).
"""
from __future__ import annotations

import base64
import contextlib
import copy
import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "lib"))
import deployment as dep  # noqa: E402

# Synthetic placeholders and runtime-generated keys only; no real key material.
SYNTH_PRIVATE_RAW = "unit-test-x25519-private-placeholder"
SYNTH_PUBLIC_RAW = "B" * 43
SYNTH_REALITY_PBK = "A" * 43
SYNTH_UUID = "00000000-0000-4000-8000-000000000001"
SYNTH_PRIVATE_PEM = "BEGIN PRIVATE KEY\nunit-test placeholder\nEND PRIVATE KEY\n"
SYNTH_PUBLIC_PEM = "BEGIN PUBLIC KEY\nunit-test placeholder\nEND PUBLIC KEY\n"


def generate_p256_pems():
    """Generate throwaway P-256 PEM keys at test runtime (never stored in Git)."""
    with tempfile.TemporaryDirectory() as tmp:
        priv = Path(tmp) / "private.pem"
        pub = Path(tmp) / "public.pem"
        subprocess.run(
            ["openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-out", str(priv)],
            check=True, capture_output=True, text=True,
        )
        subprocess.run(
            ["openssl", "pkey", "-in", str(priv), "-pubout", "-out", str(pub)],
            check=True, capture_output=True, text=True,
        )
        return priv.read_text(encoding="utf-8"), pub.read_text(encoding="utf-8")


def generate_x25519_raw():
    """Generate a throwaway X25519 keypair at test runtime (raw base64url)."""
    with tempfile.TemporaryDirectory() as tmp:
        priv = Path(tmp) / "x25519.pem"
        priv_der = Path(tmp) / "x25519.der"
        pub_der = Path(tmp) / "x25519.pub.der"
        subprocess.run(
            ["openssl", "genpkey", "-algorithm", "X25519", "-out", str(priv)],
            check=True, capture_output=True, text=True,
        )
        subprocess.run(
            ["openssl", "pkey", "-in", str(priv), "-outform", "DER", "-out", str(priv_der)],
            check=True, capture_output=True, text=True,
        )
        subprocess.run(
            ["openssl", "pkey", "-in", str(priv), "-pubout", "-outform", "DER", "-out", str(pub_der)],
            check=True, capture_output=True, text=True,
        )
        raw_private = priv_der.read_bytes()[-32:]
        raw_public = pub_der.read_bytes()[-32:]
    b64url = lambda raw: base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")
    return b64url(raw_private), b64url(raw_public)


def make_link(**overrides) -> str:
    params = {
        "encryption": "none",
        "security": "reality",
        "sni": "de.example.com",
        "fp": "firefox",
        "pbk": SYNTH_REALITY_PBK,
        "sid": "0123456789abcdef",
        "type": "tcp",
        "flow": "xtls-rprx-vision",
    }
    params.update(overrides)
    query = "&".join(f"{k}={v}" for k, v in params.items())
    return f"vless://{SYNTH_UUID}@203.0.113.20:443?{query}#test"


def make_params(**overrides) -> dict:
    params = {
        "endpoint": "198.51.100.7",
        "target": "landvps.ru:443",
        "server_name": "landvps.ru",
        "private_key": SYNTH_PRIVATE_RAW,
        "public_key": SYNTH_PUBLIC_RAW,
        "fallback_limited": True,
        "fallback_limits": {
            "upload": {"afterBytes": 5242880, "bytesPerSec": 100000, "burstBytesPerSec": 500000},
            "download": {"afterBytes": 5242880, "bytesPerSec": 100000, "burstBytesPerSec": 500000},
        },
        "clients": [
            {
                "name": "main",
                "uuid": SYNTH_UUID,
                "short_id": "0123456789abcdef",
                "spider_x": "/a1b2c3d4e5f6",
                "fingerprint": "firefox",
            }
        ],
    }
    params.update(overrides)
    return params


def make_reg(**overrides) -> dict:
    reg = {
        "device_id": "synthetic-device-id",
        "token": "synthetic-token",
        "private_key_pem": SYNTH_PRIVATE_PEM,
        "public_key_pem": SYNTH_PUBLIC_PEM,
        "addresses": ["172.16.0.2", "2606:4700:110:8a7e:e791:f27:2c49:6b3b"],
        "endpoint_host": "162.159.198.2",
        "endpoint_port": 443,
        "tls_server_name": "www.cloudflare.com",
    }
    reg.update(overrides)
    return reg


def make_upstream(**overrides) -> dict:
    parsed = dep.parse_vless_link(make_link())
    parsed.update(overrides)
    return parsed


def make_deployment():
    params = make_params()
    config = dep.build_xray_config(params, make_reg(), make_upstream())
    state = dep.build_state(params, True)
    return config, state


class ParseLinkTests(unittest.TestCase):
    def test_valid_link(self):
        parsed = dep.parse_vless_link(make_link())
        self.assertEqual(parsed["address"], "203.0.113.20")
        self.assertEqual(parsed["port"], 443)
        self.assertEqual(parsed["id"], SYNTH_UUID)
        self.assertEqual(parsed["serverName"], "de.example.com")
        self.assertEqual(parsed["fingerprint"], "firefox")
        self.assertEqual(parsed["password"], SYNTH_REALITY_PBK)
        self.assertEqual(parsed["shortId"], "0123456789abcdef")
        self.assertEqual(parsed["flow"], "xtls-rprx-vision")

    def test_ipv6_and_default_flow(self):
        link = make_link(flow="", sni="DE.Example.com", fp="Chrome")
        link = link.replace("@203.0.113.20:443", "@[2001:db8::10]:8443")
        parsed = dep.parse_vless_link(link)
        self.assertEqual(parsed["address"], "2001:db8::10")
        self.assertEqual(parsed["port"], 8443)
        self.assertEqual(parsed["serverName"], "de.example.com")
        self.assertEqual(parsed["fingerprint"], "chrome")
        self.assertEqual(parsed["flow"], "xtls-rprx-vision")

    def test_rejects_invalid_links(self):
        cases = [
            make_link(security="none"),
            make_link(type="udp"),
            make_link(flow="xtls-rprx-direct"),
            make_link(encryption="aes-128-gcm"),
            make_link(pbk="too-short"),
            make_link(sni="bad domain"),
            make_link(fp="not-a-fingerprint"),
            make_link(sid="xyz"),
            make_link(flow="xtls-rprx-vision").replace("vless://", "vmess://"),
            "vless://not-a-uuid@203.0.113.20:443?security=reality&pbk=" + SYNTH_REALITY_PBK,
            "vless://" + SYNTH_UUID + ":pass@203.0.113.20:443?security=reality&pbk=" + SYNTH_REALITY_PBK,
            "vless://" + SYNTH_UUID + "@203.0.113.20:99999?security=reality&pbk=" + SYNTH_REALITY_PBK,
        ]
        for link in cases:
            with self.subTest(link=link[:60]), self.assertRaises(dep.LinkError):
                dep.parse_vless_link(link)


class MasqueOutboundTests(unittest.TestCase):
    def test_build_masque_outbound(self):
        out = dep.build_masque_outbound(make_reg())
        self.assertEqual(out["tag"], "warp-out")
        self.assertEqual(out["protocol"], "masque")
        self.assertEqual(out["settings"]["address"], "162.159.198.2")
        self.assertEqual(out["settings"]["port"], 443)
        self.assertEqual(out["settings"]["remoteDNS"], ["1.1.1.1", "1.0.0.1"])
        tls = out["streamSettings"]["tlsSettings"]
        self.assertEqual(tls, {"serverName": "www.cloudflare.com", "alpn": ["h2"]})
        warp = out["streamSettings"]["masqueSettings"]["warp"]
        self.assertIn("BEGIN PRIVATE KEY", warp["privateKey"])
        self.assertIn("BEGIN PUBLIC KEY", warp["publicKey"])
        self.assertEqual(len(warp["address"]), 2)

    def test_rejects_bad_registration(self):
        bad_regs = [
            make_reg(endpoint_host="engage.cloudflareclient.com"),
            make_reg(endpoint_host="::1"),
            make_reg(endpoint_port=2408),
            make_reg(private_key_pem="not a key"),
            make_reg(public_key_pem="not a key"),
            make_reg(addresses=[]),
            make_reg(tls_server_name="bad host"),
            "not-an-object",
        ]
        for reg in bad_regs:
            with self.subTest(reg=str(reg)[:50]), self.assertRaises(ValueError):
                dep.build_masque_outbound(reg)


class DeploymentBuildTests(unittest.TestCase):
    def test_built_config_is_fail_closed(self):
        config, state = make_deployment()
        self.assertEqual(dep.validate_deployment(config, state), [])
        self.assertEqual([o["tag"] for o in config["outbounds"]], ["direct", "block", "cascade-admin", "warp-out"])
        self.assertEqual([r["outboundTag"] for r in config["routing"]["rules"]], ["direct", "direct", "block", "cascade-admin"])
        final_rule = config["routing"]["rules"][-1]
        self.assertEqual(final_rule["network"], "tcp,udp")
        for restricted in ("domain", "ip", "inboundTag", "user", "port", "source"):
            self.assertNotIn(restricted, final_rule)
        self.assertFalse(any(r.get("outboundTag") == "warp-out" for r in config["routing"]["rules"]))
        cascade = next(o for o in config["outbounds"] if o["tag"] == "cascade-admin")
        self.assertEqual(cascade["streamSettings"]["sockopt"]["dialerProxy"], "warp-out")
        self.assertEqual(cascade["streamSettings"]["sockopt"]["domainStrategy"], "ForceIPv4")
        self.assertEqual(config["inbounds"][0]["streamSettings"]["realitySettings"]["target"], "landvps.ru:443")
        self.assertIn("limitFallbackUpload", config["inbounds"][0]["streamSettings"]["realitySettings"])
        self.assertEqual(state["clients"][0]["name"], "main")

    def test_fallback_limits_optional(self):
        params = make_params(fallback_limited=False)
        params.pop("fallback_limits")
        config = dep.build_xray_config(params, make_reg(), make_upstream())
        state = dep.build_state(params, False)
        self.assertEqual(dep.validate_deployment(config, state), [])
        reality = config["inbounds"][0]["streamSettings"]["realitySettings"]
        self.assertNotIn("limitFallbackUpload", reality)
        self.assertNotIn("limitFallbackDownload", reality)

    def test_print_no_secrets_on_validate(self):
        config, state = make_deployment()
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(dep.validate_deployment(config, state), [])
        self.assertEqual(out.getvalue(), "")


class TamperRejectionTests(unittest.TestCase):
    def assertRejected(self, mutate, message_part=None):
        config, state = make_deployment()
        mutate(config, state)
        errors = dep.validate_deployment(config, state)
        self.assertTrue(errors, "tampered deployment must be rejected")
        if message_part:
            self.assertTrue(any(message_part in e for e in errors), errors)

    def test_direct_or_warp_fallback_rules_rejected(self):
        def final_to_direct(c, s):
            c["routing"]["rules"][-1]["outboundTag"] = "direct"

        def final_to_warp(c, s):
            c["routing"]["rules"][-1]["outboundTag"] = "warp-out"

        def add_warp_rule(c, s):
            c["routing"]["rules"].insert(0, {"type": "field", "outboundTag": "warp-out", "network": "tcp,udp"})

        def restrict_final(c, s):
            c["routing"]["rules"][-1]["domain"] = ["example.com"]

        def restrict_final_protocol(c, s):
            c["routing"]["rules"][-1]["protocol"] = ["http"]

        def restrict_final_attrs(c, s):
            c["routing"]["rules"][-1]["attrs"] = {":method": "GET"}

        self.assertRejected(final_to_direct, "final rule")
        self.assertRejected(final_to_warp, "forbidden outboundTag")
        self.assertRejected(add_warp_rule, "four fail-closed rules")
        self.assertRejected(restrict_final, "must not be restricted")
        self.assertRejected(restrict_final_protocol, "extra fields: protocol")
        self.assertRejected(restrict_final_attrs, "extra fields: attrs")

    def test_ru_rules_cannot_be_broadened(self):
        def extra_direct_domain(c, s):
            c["routing"]["rules"][0]["domain"].append("example.com")

        def extra_direct_ip(c, s):
            c["routing"]["rules"][1]["ip"].append("0.0.0.0/0")

        def extra_block_domain(c, s):
            c["routing"]["rules"][2]["domain"] = ["geosite:category-ads-all", "example.com"]

        self.assertRejected(extra_direct_domain, "exactly the RU domains")
        self.assertRejected(extra_direct_ip, "exactly the RU IP list")
        self.assertRejected(extra_block_domain, "third routing rule")

    def test_missing_fallback_limits_rejected(self):
        def drop_limits(c, s):
            del c["inbounds"][0]["streamSettings"]["realitySettings"]["limitFallbackUpload"]

        self.assertRejected(drop_limits, "fallback_limited=true")

    def test_direct_warp_state_flag_must_be_false(self):
        def string_flag(c, s):
            s["clients"][0]["warp"] = "yes"

        self.assertRejected(string_flag, "direct WARP")

    def test_cascade_must_use_warp_dialer(self):
        def drop_dialer(c, s):
            del c["outbounds"][2]["streamSettings"]["sockopt"]["dialerProxy"]

        def wrong_dialer(c, s):
            c["outbounds"][2]["streamSettings"]["sockopt"]["dialerProxy"] = "direct"

        def wrong_domain_strategy(c, s):
            c["outbounds"][2]["streamSettings"]["sockopt"]["domainStrategy"] = "AsIs"

        def settings_override(c, s):
            c["outbounds"][2]["settings"]["dialerProxy"] = "direct"

        def root_proxy_settings(c, s):
            c["outbounds"][2]["proxySettings"] = {"tag": "direct"}

        self.assertRejected(drop_dialer, "dialerProxy")
        self.assertRejected(wrong_dialer, "dialerProxy")
        self.assertRejected(wrong_domain_strategy, "ForceIPv4")
        self.assertRejected(settings_override, "override dialerProxy")
        self.assertRejected(root_proxy_settings, "root proxySettings")

    def test_masque_tls_verification_required(self):
        def insecure(c, s):
            c["outbounds"][3]["streamSettings"]["tlsSettings"]["allowInsecure"] = True

        def alpn(c, s):
            c["outbounds"][3]["streamSettings"]["tlsSettings"]["alpn"] = ["h2", "http/1.1"]

        def wireguard_default(c, s):
            c["outbounds"][3] = {"tag": "warp-out", "protocol": "wireguard", "settings": {}}

        def wrong_port(c, s):
            c["outbounds"][3]["settings"]["port"] = 2408

        self.assertRejected(insecure, "TLS verification")
        self.assertRejected(alpn, "ALPN")
        self.assertRejected(wireguard_default, "noKernelTun")
        self.assertRejected(wrong_port, "port must be 443")

    def test_optional_wireguard_fallback_strict(self):
        def to_wireguard(c, s, **overrides):
            settings = {
                "secretKey": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
                "address": ["172.16.0.2/32"],
                "peers": [{
                    "publicKey": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
                    "endpoint": "engage.cloudflareclient.com:2408",
                    "allowedIPs": ["0.0.0.0/0", "::/0"],
                    "keepAlive": 25,
                }],
                "mtu": 1280,
                "reserved": [0, 0, 0],
                "remoteDNS": ["1.1.1.1"],
                "noKernelTun": True,
            }
            settings.update(overrides)
            c["outbounds"][3] = {
                "tag": "warp-out",
                "protocol": "wireguard",
                "settings": settings,
                "streamSettings": {"sockopt": {"domainStrategy": "ForceIPv4"}},
            }

        config, state = make_deployment()
        to_wireguard(config, state)
        self.assertEqual(dep.validate_deployment(config, state), [])

        self.assertRejected(lambda c, s: to_wireguard(c, s, noKernelTun=False), "noKernelTun")
        self.assertRejected(lambda c, s: to_wireguard(c, s, reserved=[1, 2]), "three bytes")
        self.assertRejected(lambda c, s: to_wireguard(c, s, peers=[]), "peers")

    def test_state_and_client_tampering(self):
        def state_warp(c, s):
            s["clients"][0]["warp"] = True

        def wrong_client_uuid(c, s):
            s["clients"][0]["uuid"] = "00000000-0000-4000-8000-000000000002"

        def extra_client(c, s):
            s["clients"].append(dict(s["clients"][0], name="extra", uuid="00000000-0000-4000-8000-000000000003"))

        def invalid_endpoint(c, s):
            s["endpoint"] = "not a host"

        def fallback_mismatch(c, s):
            s["fallback_limited"] = False

        def extra_outbound(c, s):
            c["outbounds"].append({"tag": "warp-direct", "protocol": "freedom"})

        def invalid_target(c, s):
            s["target"] = "bad domain:443"
            c["inbounds"][0]["streamSettings"]["realitySettings"]["target"] = "bad domain:443"

        def invalid_public_key(c, s):
            s["public_key"] = "not-a-public-key"

        self.assertRejected(state_warp, "direct WARP")
        self.assertRejected(wrong_client_uuid, "UUID")
        self.assertRejected(extra_client, "client names differ")
        self.assertRejected(invalid_endpoint, "endpoint")
        self.assertRejected(fallback_mismatch, "fallback_limited=false")
        self.assertRejected(extra_outbound, "outbound tags must be exactly")
        self.assertRejected(invalid_target, "target domain is invalid")
        self.assertRejected(invalid_public_key, "public_key is invalid")

    def test_inbound_must_stay_reality_vision(self):
        def wrong_flow(c, s):
            c["inbounds"][0]["settings"]["clients"][0]["flow"] = ""

        def show_keys(c, s):
            c["inbounds"][0]["streamSettings"]["realitySettings"]["show"] = True

        def wrong_target(c, s):
            c["inbounds"][0]["streamSettings"]["realitySettings"]["target"] = "example.com:443"

        self.assertRejected(wrong_flow, "xtls-rprx-vision")
        self.assertRejected(show_keys, "show must be false")
        self.assertRejected(wrong_target, "REALITY target")


class CliTests(unittest.TestCase):
    def test_cli_build_masque_validate_replace(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            params = tmp_path / "params.json"
            reg = tmp_path / "reg.json"
            upstream = tmp_path / "upstream.json"
            config = tmp_path / "config.json"
            state = tmp_path / "state.json"
            new_upstream = tmp_path / "upstream2.json"
            config2 = tmp_path / "config2.json"
            outbound = tmp_path / "warp-out.json"
            params.write_text(json.dumps(make_params()), encoding="utf-8")
            reg.write_text(json.dumps(make_reg()), encoding="utf-8")
            upstream.write_text(json.dumps(make_upstream()), encoding="utf-8")

            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(dep.main([
                    "build", "--params", str(params), "--warp-reg", str(reg),
                    "--upstream", str(upstream), "--config-out", str(config),
                    "--state-out", str(state),
                ]), 0)
            self.assertEqual(dep.load_json(str(config))["outbounds"][2]["tag"], "cascade-admin")
            if os.name == "posix":
                self.assertEqual(stat.S_IMODE(config.stat().st_mode), 0o600)
                self.assertEqual(stat.S_IMODE(state.stat().st_mode), 0o600)

            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(dep.main(["masque-outbound", "--warp-reg", str(reg), "--out", str(outbound)]), 0)
            self.assertEqual(dep.load_json(str(outbound))["protocol"], "masque")
            if os.name == "posix":
                self.assertEqual(stat.S_IMODE(outbound.stat().st_mode), 0o600)

            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(dep.main(["validate", "--config", str(config), "--state", str(state)]), 0)

            new_upstream.write_text(json.dumps(make_upstream(address="203.0.113.99", port=8443, serverName="de2.example.com")), encoding="utf-8")
            self.assertEqual(dep.main([
                "replace-upstream", "--config-in", str(config), "--state", str(state),
                "--upstream", str(new_upstream), "--config-out", str(config2),
            ]), 0)
            replaced = dep.load_json(str(config2))
            cascade = next(o for o in replaced["outbounds"] if o["tag"] == "cascade-admin")
            self.assertEqual(cascade["settings"]["address"], "203.0.113.99")
            self.assertEqual(cascade["settings"]["port"], 8443)
            self.assertEqual(cascade["streamSettings"]["sockopt"]["dialerProxy"], "warp-out")
            self.assertEqual(dep.validate_deployment(replaced, dep.load_json(str(state))), [])

            tampered = copy.deepcopy(dep.load_json(str(config)))
            tampered["routing"]["rules"][-1]["outboundTag"] = "direct"
            bad = tmp_path / "bad.json"
            bad.write_text(json.dumps(tampered), encoding="utf-8")
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                self.assertEqual(dep.main(["validate", "--config", str(bad), "--state", str(state)]), 1)
            self.assertIn("FAIL:", err.getvalue())

    def test_parse_link_cli_redacts_secret_on_error(self):
        secret_link = make_link(pbk="SECRETSECRETSECRETSECRETSECRETSECRETSECRETSECRETS")
        old_stdin = sys.stdin
        sys.stdin = io.StringIO(secret_link)
        err = io.StringIO()
        try:
            with contextlib.redirect_stderr(err):
                self.assertEqual(dep.main(["parse-link"]), 1)
        finally:
            sys.stdin = old_stdin
        self.assertNotIn("SECRETSECRET", err.getvalue())

    @unittest.skipUnless(os.environ.get("XRAY_BIN"), "XRAY_BIN is not set; skipping live xray run -test")
    def test_generated_config_passes_xray_test(self):
        try:
            private_pem, public_pem = generate_p256_pems()
            inbound_private, inbound_public = generate_x25519_raw()
        except (OSError, subprocess.CalledProcessError) as exc:
            self.skipTest(f"openssl is unavailable for synthetic key generation: {exc}")
        params = make_params(private_key=inbound_private, public_key=inbound_public)
        config = dep.build_xray_config(
            params,
            make_reg(private_key_pem=private_pem, public_key_pem=public_pem),
            make_upstream(password=inbound_public),
        )
        with tempfile.TemporaryDirectory() as tmp:
            cfg = Path(tmp) / "config.json"
            cfg.write_text(json.dumps(config), encoding="utf-8")
            proc = subprocess.run(
                [os.environ["XRAY_BIN"], "run", "-test", "-config", str(cfg)],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
