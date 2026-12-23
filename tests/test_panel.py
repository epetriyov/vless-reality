"""Офлайн-тесты чистых функций lib/panel.py (ADR-009 RU auto). Запуск: python3 -I -m unittest discover -s tests"""
import copy
import json
import os
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "lib"))
import panel  # noqa: E402

CTX = {"DOMAIN": "example.com", "RU_HOST": "ru.example.com", "FOREIGN_HOST": "foreign.example.com",
       "SUB_HOST": "sub.example.com", "RU_XHTTP_PATH": "pathpathpath", "FOREIGN_REALITY_PRIV": "p1",
       "FOREIGN_REALITY_PUB": "p2", "FOREIGN_SHORT_ID": "s1", "RU_REALITY_PRIV": "p3", "RU_SHORT_ID": "s2",
       "BRIDGE_VLESS_UUID": "b", "SUBAPI_VLESS_UUID": "c"}
DEFAULT_TPL = {"dns": {"servers": ["1.1.1.1"]}, "routing": {"rules": []},
               "inbounds": [{"tag": "socks"}, {"tag": "http"}],
               "outbounds": [{"tag": "direct", "protocol": "freedom"}, {"tag": "block", "protocol": "blackhole"}, {"tag": "x"}]}


def inb(cfg, tag):
    return next(i for i in cfg["inbounds"] if i["tag"] == tag)


class RuBridgeProfile(unittest.TestCase):
    def setUp(self):
        self.cfg = panel.load_profile("ru-bridge", CTX)

    def test_reality_has_two_fallbacks_to_xhttp(self):
        port = inb(self.cfg, "ru-xhttp")["port"]
        dest = "127.0.0.1:%d" % port
        self.assertEqual(inb(self.cfg, "ru-reality")["settings"]["fallbacks"],
                         [{"dest": dest, "xver": 0}, {"alpn": "h2", "dest": dest, "xver": 0}])

    def test_ru_rx_inbound_mirrors_reality_and_xhttp(self):
        rx, rl, xh = inb(self.cfg, "ru-rx"), inb(self.cfg, "ru-reality"), inb(self.cfg, "ru-xhttp")
        self.assertEqual((rx["listen"], rx["port"]), ("127.0.0.1", 3084))
        ss = rx["streamSettings"]
        self.assertEqual((ss["network"], ss["security"]), ("xhttp", "reality"))
        self.assertEqual(ss["realitySettings"], rl["streamSettings"]["realitySettings"])
        self.assertEqual(ss["xhttpSettings"], xh["streamSettings"]["xhttpSettings"])
        self.assertEqual(rx["settings"], {"clients": [], "decryption": "none"})


class ForeignExitProfile(unittest.TestCase):
    def test_foreign_bridge_matches_ru_outbounds(self):
        target = panel.load_profile("foreign-exit", dict(CTX, SUBAPI_ID="42"))
        inbound = inb(target, "foreign-bridge")
        reality = inbound["streamSettings"]["realitySettings"]
        self.assertEqual(target["routing"]["rules"][0]["inboundTag"], ["foreign-bridge"])
        ru = panel.load_profile("ru-bridge", CTX)
        outbounds = {o["tag"]: o for o in ru["outbounds"]}
        for tag in ("to-foreign", "to-foreign-subapi"):
            outbound = outbounds[tag]
            self.assertEqual(outbound["settings"]["vnext"][0]["address"], CTX["FOREIGN_HOST"])
            options = outbound["streamSettings"]["realitySettings"]
            self.assertIn(options["serverName"], reality["serverNames"])
            self.assertIn(options["shortId"], reality["shortIds"])
            self.assertEqual(options["publicKey"], CTX["FOREIGN_REALITY_PUB"])
        for rule in ru["routing"]["rules"]:
            self.assertIn(rule["outboundTag"], outbounds)

    def test_googlevideo_block_requires_both_domain_and_ru_ip(self):
        routing = panel.load_profile("foreign-exit", dict(CTX, SUBAPI_ID="42"))["routing"]
        self.assertEqual(routing["domainStrategy"], "IPIfNonMatch")
        rules = routing["rules"]
        self.assertEqual(rules[0]["outboundTag"], "PANEL-LOCAL")
        self.assertEqual(rules[1], {"domain": ["domain:googlevideo.com"], "ip": ["geoip:ru"],
                                    "outboundTag": "BLOCK"})
        self.assertEqual(rules[2], {"ip": ["geoip:private"], "outboundTag": "BLOCK"})


class RuAutoTemplate(unittest.TestCase):
    def setUp(self):
        self.t = panel.build_ru_auto_template(DEFAULT_TPL, "example.com")

    def test_default_not_mutated_and_only_direct_block(self):
        self.assertEqual(DEFAULT_TPL["outbounds"][2], {"tag": "x"})
        self.assertEqual([o["tag"] for o in self.t["outbounds"]], ["direct", "block"])
        self.assertEqual([i["tag"] for i in self.t["inbounds"]], ["socks", "http"])

    def test_balancer_and_observatory(self):
        b = self.t["routing"]["balancers"]
        self.assertEqual(b, [{"tag": "ru-auto", "selector": ["RU RX"], "strategy": {"type": "leastPing"},
                              "fallbackTag": "RU XHTTP fb"}])
        ping = self.t["burstObservatory"]["pingConfig"]
        self.assertEqual((ping["interval"], ping["sampling"]), ("3m", 1))
        self.assertEqual(self.t["burstObservatory"]["subjectSelector"], ["RU RX"])

    def test_inject_hosts_only_hidden_sources(self):
        inj = self.t["remnawave"]["injectHosts"]
        self.assertEqual(len(inj), 1)
        self.assertEqual(inj[0]["selectFrom"], "HIDDEN")
        self.assertTrue(inj[0]["useHostRemarkAsTag"])
        self.assertEqual(inj[0]["selector"], {"type": "remarkRegex", "pattern": "^(RU RX|RU XHTTP fb)$"})

    def test_routing_rules_order(self):
        r = self.t["routing"]["rules"]
        self.assertEqual(len(r), 8)
        self.assertEqual(r[0], {"type": "field", "domain": ["domain:example.com"], "balancerTag": "ru-auto"})
        self.assertEqual(r[-2], {"type": "field", "ip": ["geoip:ru"], "outboundTag": "direct"})
        self.assertEqual(r[-1], {"type": "field", "network": "tcp,udp", "balancerTag": "ru-auto"})
        self.assertIn("domain:ru", r[3]["domain"])
        self.assertEqual(r[4]["protocol"], ["bittorrent"])

    def test_youtube_before_geoip_ru(self):
        rules = self.t["routing"]["rules"]
        self.assertEqual(rules[-3], {"type": "field", "balancerTag": "ru-auto", "domain": [
            "domain:googlevideo.com", "domain:youtube.com", "domain:ytimg.com", "domain:ggpht.com",
            "domain:youtu.be", "domain:youtube-nocookie.com", "domain:youtubei.googleapis.com"]})

    def test_route_only_preserves_default_and_other_fields(self):
        default = copy.deepcopy(DEFAULT_TPL)
        sn = {"enabled": True, "routeOnly": False, "destOverride": ["http", "tls", "quic"]}
        default["inbounds"][0]["sniffing"] = copy.deepcopy(sn)
        default["inbounds"].append({"sniffing": {}})
        ins = panel.build_ru_auto_template(default, "example.com")["inbounds"]
        self.assertEqual(ins[0]["sniffing"], dict(sn, routeOnly=True))
        self.assertNotIn("sniffing", ins[1])
        self.assertEqual(ins[2]["sniffing"], {"routeOnly": True})
        self.assertEqual(default["inbounds"][0]["sniffing"], sn)

    def test_dns_first_server_is_cloudflare(self):
        self.assertEqual(self.t["dns"]["servers"][0], "1.1.1.1")

    def test_only_given_domain_in_templates(self):
        self.assertEqual(json.dumps(self.t).count("example.com"), 1)

    def test_create_body_has_only_name_and_type(self):
        self.assertEqual(panel.template_create_body(), {"name": "ru-auto", "templateType": "XRAY_JSON"})

    def test_patch_body_carries_content(self):
        b = panel.template_patch_body("u-1", DEFAULT_TPL, "example.com")
        self.assertEqual((b["uuid"], b["name"], b["templateType"]), ("u-1", "ru-auto", "XRAY_JSON"))
        self.assertEqual(b["templateJson"], self.t)


class RuAutoHosts(unittest.TestCase):
    def setUp(self):
        self.ref = lambda u: {"configProfileUuid": "p", "configProfileInboundUuid": u}

    def test_rx_host_hidden_xjson_only(self):
        h = panel.rx_host_body("RU", "pth", "p", "rx-u", "firefox")
        self.assertTrue(h["isHidden"])
        self.assertEqual(h["remark"], "RU RX")
        self.assertEqual(h["path"], "/pth")
        self.assertEqual(h["securityLayer"], "DEFAULT")
        self.assertEqual(sorted(h["excludeFromSubscriptionTypes"]),
                         sorted(["XRAY_BASE64", "MIHOMO", "STASH", "CLASH", "SINGBOX"]))
        self.assertEqual(h["xhttpExtraParams"]["xmux"]["maxConnections"], 2)

    def test_fb_host_on_sub_with_single_connection(self):
        h = panel.fb_host_body("sub.example.com", "pth", "p", "xh-u", "firefox")
        self.assertEqual((h["address"], h["sni"], h["alpn"], h["securityLayer"]), ("sub.example.com",) * 2 + ("h2", "TLS"))
        self.assertTrue(h["isHidden"])
        self.assertEqual(h["xhttpExtraParams"]["xmux"]["maxConnections"], 1)
        self.assertNotIn("XRAY_JSON", h["excludeFromSubscriptionTypes"])

    def test_xmux_not_shared_between_hosts(self):
        a = panel.rx_host_body("RU", "pth", "p", "u", "firefox")
        b = panel.fb_host_body("sub", "pth", "p", "u", "firefox")
        self.assertNotEqual(a["xhttpExtraParams"]["xmux"], b["xhttpExtraParams"]["xmux"])
        self.assertEqual(panel.XMUX["maxConnections"], 2)

    def test_auto_host_visible_with_template(self):
        h = panel.auto_host_body("ru.example.com", "p", "rl-u", "tpl-u")
        self.assertFalse(h["isHidden"])
        self.assertEqual((h["remark"], h["xrayJsonTemplateUuid"]), ("RU auto", "tpl-u"))
        self.assertNotIn("XRAY_JSON", h["excludeFromSubscriptionTypes"])

    def test_host_order_auto_first(self):
        order = panel.host_order({"RU Reality": "1", "RU XHTTP": "2", "RU auto": "3", "RU RX": "4", "RU XHTTP fb": "5"})
        self.assertEqual(order, ["3", "1", "2", "4", "5"])


SETTINGS = {"uuid": "s", "responseRules": {"settings": {"x": 1}, "rules": [
    {"name": "Browser", "enabled": True, "operator": "AND", "responseType": "BROWSER",
     "conditions": [{"headerName": "accept", "operator": "CONTAINS", "value": "text/html", "caseSensitive": False}],
     "responseModifications": {"a": 1}},
    {"name": "Fallback Base64", "enabled": True, "operator": "AND", "responseType": "XRAY_BASE64", "conditions": []}]}}


class HappResponseRule(unittest.TestCase):
    def rules(self, s):
        return s["responseRules"]["rules"]

    def test_inserted_right_before_fallback(self):
        out = panel.with_happ_rule(SETTINGS)
        self.assertEqual([r["name"] for r in self.rules(out)], ["Browser", "Happ (ADR-009)", "Fallback Base64"])

    def test_rule_content_whitelist(self):
        r = self.rules(panel.with_happ_rule(SETTINGS))[1]
        self.assertEqual(r["responseType"], "XRAY_JSON")
        self.assertNotIn("responseModifications", r)
        c = r["conditions"][0]
        self.assertEqual((c["headerName"], c["operator"], c["value"], c["caseSensitive"]),
                         ("user-agent", "CONTAINS", "happ", False))

    def test_idempotent_and_input_intact(self):
        before = copy.deepcopy(SETTINGS)
        once = panel.with_happ_rule(SETTINGS)
        self.assertEqual(panel.with_happ_rule(once), once)
        self.assertEqual(SETTINGS, before)

    def test_no_fallback_raises(self):
        s = copy.deepcopy(SETTINGS)
        s["responseRules"]["rules"].pop()
        with self.assertRaises(ValueError):
            panel.with_happ_rule(s)

    def test_default_condition_shape_without_sample(self):
        s = copy.deepcopy(SETTINGS)
        s["responseRules"]["rules"].pop(0)
        r = self.rules(panel.with_happ_rule(s))[0]
        self.assertEqual(r["conditions"][0]["value"], "happ")


class Markers(unittest.TestCase):
    def test_template_marker_requires_balancer(self):
        t = panel.build_ru_auto_template(DEFAULT_TPL, "example.com")
        self.assertTrue(panel.template_marker_ok(t))
        t["routing"]["balancers"] = []
        self.assertFalse(panel.template_marker_ok(t))
        self.assertFalse(panel.template_marker_ok(None))

    def test_happ_rule_in_place_before_fallback(self):
        self.assertFalse(panel.happ_rule_in_place(SETTINGS))
        self.assertTrue(panel.happ_rule_in_place(panel.with_happ_rule(SETTINGS)))
        bad = copy.deepcopy(SETTINGS)
        bad["responseRules"]["rules"].append(panel.happ_rule(None))
        self.assertFalse(panel.happ_rule_in_place(bad))


if __name__ == "__main__":
    unittest.main()
