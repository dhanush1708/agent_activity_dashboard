import unittest
from configure import metadata


class ConfigTests(unittest.TestCase):
    def test_local(self):
        self.assertEqual(metadata({}, None), {})

    def test_scoped_exception(self):
        host = "desktop.example.ts.net"
        info = metadata({}, {"host": host, "user": "alex"})
        self.assertEqual(info["WindowsHostKeyAlias"], host)
        self.assertEqual(info["NSAppTransportSecurity"], {"NSExceptionDomains": {
            host: {"NSExceptionAllowsInsecureHTTPLoads": True}}})

    def test_reject_invalid_settings(self):
        for bad in ({"host": "other.example.org"}, {"user": "-oProxyCommand=bad"},
                    {"dashboardPath": "../other.py"}, {"password": "no"},
                    {"hostKeyAlias": "x\nStrictHostKeyChecking no"}):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                metadata({}, {"host": "desktop.example.ts.net", "user": "alex", **bad})
