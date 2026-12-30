import io
import importlib.util
import json
import pathlib
import sys
import types
import unittest
from unittest import mock


def _load_functions_module():
    path = pathlib.Path(__file__).resolve().parents[1] / "files/initrd/opt/rr/include/functions.py"
    injected_click = False
    if "click" not in sys.modules:
        try:
            import click  # noqa: F401
        except ModuleNotFoundError:
            stub = types.ModuleType("click")
            stub.group = lambda *a, **kw: (lambda fn: fn)
            stub.option = lambda *a, **kw: (lambda fn: fn)
            stub.echo = lambda *a, **kw: None
            stub.IntRange = lambda *a, **kw: None
            stub.UsageError = RuntimeError

            def _command(*a, **kw):
                def _decorator(fn):
                    return types.SimpleNamespace(callback=fn)
                return _decorator

            class _CliStub:
                @staticmethod
                def command(*a, **kw):
                    return _command(*a, **kw)

            stub.group = lambda *a, **kw: (lambda fn: _CliStub())
            sys.modules["click"] = stub
            injected_click = True

    try:
        spec = importlib.util.spec_from_file_location("rr_functions_under_test", path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    finally:
        if injected_click:
            sys.modules.pop("click", None)


fn = _load_functions_module()


def _invoke_callback(cmd, *args, **kwargs):
    return getattr(cmd, "callback", cmd)(*args, **kwargs)


class SynologyParserTest(unittest.TestCase):
    def test_legacy_dict_info_shape(self):
        payload = {
            "info": {
                "system": {
                    "detail": [
                        {
                            "items": [
                                {
                                    "dname": "DSM 7.2.2",
                                    "build_ver": "7.2.2",
                                    "build_num": "72806",
                                    "nano": 0,
                                    "required_ver": "7.2",
                                    "files": [
                                        {
                                            "url": "https://example.invalid/DSM_DS920+.pat?token=abc",
                                            "checksum": "deadbeef",
                                        }
                                    ],
                                }
                            ]
                        }
                    ]
                },
                "pubVers": [{"build": 64570}, {"build": 69057}],
                "productVers": [
                    {
                        "version": "7.2",
                        "versions": [{"build": 72806}],
                    }
                ],
            }
        }
        item = fn._get_system_item(payload)
        self.assertIsNotNone(item)
        self.assertEqual(item["build_num"], "72806")
        pats = fn._extract_pats_from_payload(payload, "7.2")
        self.assertEqual(
            pats,
            {
                "7.2.2-72806-0": {
                    "url": "https://example.invalid/DSM_DS920+.pat",
                    "sum": "deadbeef",
                }
            },
        )

    def test_list_info_and_nested_enterprise_item(self):
        payload = {
            "info": [
                {"pubVers": [{"build": 69057}]},
                {
                    "nested": {
                        "items": [
                            {
                                "dname": "DSM Enterprise Edition",
                                "build_ver": "7.3.0",
                                "required_ver": "7.3.1",
                                "build_num": "80001",
                                "nano": 2,
                                "files": [{"url": "https://example.invalid/ent.pat?sig=1"}],
                            }
                        ]
                    },
                    "productVers": [
                        {
                            "version": "7.3",
                            "versions": [{"build": 80002}],
                        }
                    ],
                },
            ]
        }
        self.assertEqual(len(fn._get_info_entries(payload)), 2)
        self.assertEqual(fn._get_info_list(payload, "pubVers"), [{"build": 69057}])

        def fake_steps(from_ver, to_ver):
            self.assertEqual(from_ver, 69057)
            self.assertEqual(to_ver, 80002)
            return {
                "upgrade_steps": [
                    {
                        "full_patch": True,
                        "dname": "DSM 7.3",
                        "build_ver": "7.3.1",
                        "build_num": "80002",
                        "nano": 0,
                        "files": [{"url": "https://example.invalid/ok.pat?x=1", "checksum": "1111"}],
                    },
                    {
                        "full_patch": True,
                        "dname": "DSM 7.3",
                        "build_ver": "7.3.1",
                        "build_num": "80003",
                        "nano": 0,
                        "files": [{"url": "https://example.invalid/blocked.pat", "checksum": "2222"}],
                    },
                ]
            }

        pats = fn._extract_pats_from_payload(
            payload,
            "7.3",
            fetch_steps=fake_steps,
            check_url=lambda url: "blocked" not in url,
        )
        self.assertEqual(
            pats,
            {
                "7.3.1-80001-2": {
                    "url": "https://example.invalid/ent.pat",
                    "sum": "0" * 32,
                },
                "7.3.1-80002-0": {
                    "url": "https://example.invalid/ok.pat",
                    "sum": "1111",
                },
            },
        )

    def test_empty_and_malformed_payloads_return_empty_dict(self):
        for payload in (None, [], {}, {"info": None}, {"info": "bad"}, {"info": {"system": {}}}):
            self.assertIsNone(fn._get_system_item(payload))
            self.assertEqual(fn._extract_pats_from_payload(payload, "7.2"), {})

    def test_getpats4mv_falls_back_to_synology_cn(self):
        calls = []
        cn_payload = {
            "info": {
                "system": {
                    "detail": [
                        {
                            "items": [
                                {
                                    "dname": "DSM 7.2.2",
                                    "build_ver": "7.2.2",
                                    "build_num": "72806",
                                    "nano": 0,
                                    "required_ver": "7.2",
                                    "files": [{"url": "https://cndl.synology.cn/test.pat?a=1", "checksum": "abcd"}],
                                }
                            ]
                        }
                    ]
                },
                "pubVers": [],
                "productVers": [],
            }
        }

        class FakeResp:
            def __init__(self, text, status_code=200):
                self.text = text
                self.status_code = status_code
                self.encoding = None

            def raise_for_status(self):
                if self.status_code >= 400:
                    raise RuntimeError(f"HTTP {self.status_code}")

        class FakeSession:
            def mount(self, *_a, **_kw):
                pass

            def get(self, url, **_kw):
                calls.append(url)
                if "www.synology.com" in url:
                    raise RuntimeError("primary unreachable")
                return FakeResp(json.dumps(cn_payload))

            def head(self, *_a, **_kw):
                return FakeResp("", 200)

        fake_requests = types.ModuleType("requests")
        fake_requests.Session = FakeSession
        fake_adapters = types.ModuleType("requests.adapters")
        fake_adapters.HTTPAdapter = lambda **_kw: object()
        fake_pkg = types.ModuleType("requests.packages")
        fake_pkg_u3 = types.ModuleType("requests.packages.urllib3")
        fake_pkg_u3_util = types.ModuleType("requests.packages.urllib3.util")
        fake_pkg_u3_retry = types.ModuleType("requests.packages.urllib3.util.retry")
        fake_pkg_u3_retry.Retry = lambda **_kw: object()
        fake_urllib3 = types.ModuleType("urllib3")
        fake_urllib3.disable_warnings = lambda *_a, **_kw: None
        fake_urllib3.exceptions = types.SimpleNamespace(InsecureRequestWarning=Warning)

        stubs = {
            "requests": fake_requests,
            "requests.adapters": fake_adapters,
            "requests.packages": fake_pkg,
            "requests.packages.urllib3": fake_pkg_u3,
            "requests.packages.urllib3.util": fake_pkg_u3_util,
            "requests.packages.urllib3.util.retry": fake_pkg_u3_retry,
            "urllib3": fake_urllib3,
        }
        buf = io.StringIO()
        with mock.patch.dict(sys.modules, stubs), \
             mock.patch.object(fn, "_resolve_and_set_hosts", return_value=True), \
             mock.patch("sys.stdout", buf):
            _invoke_callback(fn.getpats4mv, "DS920+", "7.2")

        self.assertTrue(any("www.synology.com" in u for u in calls))
        self.assertTrue(any("www.synology.cn" in u for u in calls))
        self.assertEqual(
            json.loads(buf.getvalue()),
            {"7.2.2-72806-0": {"url": "https://cndl.synology.cn/test.pat", "sum": "abcd"}},
        )

    def test_offline_models_from_repo_docs(self):
        models = fn._load_offline_models(["epyc7002"])
        self.assertTrue(models)
        self.assertTrue(any(m["name"] == "SA6400" and m["arch"] == "epyc7002" for m in models))

    def test_offline_pats_from_repo_docs(self):
        pats = fn._load_offline_pats("DS1019+", "7.2")
        self.assertTrue(pats)
        self.assertTrue(all(k.startswith("7.2") for k in pats))
        first = next(iter(pats.values()))
        self.assertIn("url", first)
        self.assertIn("sum", first)

    def test_getmodels_falls_back_to_offline_catalog(self):
        import tempfile

        class FailingSession:
            def mount(self, *_a, **_kw):
                pass

            def get(self, *_a, **_kw):
                raise RuntimeError("offline")

        fake_requests = types.ModuleType("requests")
        fake_requests.Session = FailingSession
        fake_adapters = types.ModuleType("requests.adapters")
        fake_adapters.HTTPAdapter = lambda **_kw: object()
        fake_pkg = types.ModuleType("requests.packages")
        fake_pkg_u3 = types.ModuleType("requests.packages.urllib3")
        fake_pkg_u3_util = types.ModuleType("requests.packages.urllib3.util")
        fake_pkg_u3_retry = types.ModuleType("requests.packages.urllib3.util.retry")
        fake_pkg_u3_retry.Retry = lambda **_kw: object()
        fake_urllib3 = types.ModuleType("urllib3")
        fake_urllib3.disable_warnings = lambda *_a, **_kw: None
        fake_urllib3.exceptions = types.SimpleNamespace(InsecureRequestWarning=Warning)

        stubs = {
            "requests": fake_requests,
            "requests.adapters": fake_adapters,
            "requests.packages": fake_pkg,
            "requests.packages.urllib3": fake_pkg_u3,
            "requests.packages.urllib3.util": fake_pkg_u3_util,
            "requests.packages.urllib3.util.retry": fake_pkg_u3_retry,
            "urllib3": fake_urllib3,
        }
        with tempfile.TemporaryDirectory() as tmp:
            (pathlib.Path(tmp) / "models.json").write_text(
                json.dumps({"apollolake": {"models": ["DS918+"]}, "epyc7002": {"models": ["SA6400"]}}),
                encoding="utf-8",
            )
            buf = io.StringIO()
            with mock.patch.dict(sys.modules, stubs), \
                 mock.patch.dict("os.environ", {"RR_OFFLINE_DATA_DIR": tmp}), \
                 mock.patch.object(fn, "_resolve_and_set_hosts", return_value=True), \
                 mock.patch("sys.stdout", buf):
                _invoke_callback(fn.getmodels, "apollolake")
            self.assertEqual(json.loads(buf.getvalue()), [{"name": "DS918+", "arch": "apollolake"}])

    def test_getpats4mv_falls_back_to_offline_catalog(self):
        import tempfile

        class FailingSession:
            def mount(self, *_a, **_kw):
                pass

            def get(self, *_a, **_kw):
                raise RuntimeError("offline")

            def head(self, *_a, **_kw):
                raise RuntimeError("offline")

        fake_requests = types.ModuleType("requests")
        fake_requests.Session = FailingSession
        fake_adapters = types.ModuleType("requests.adapters")
        fake_adapters.HTTPAdapter = lambda **_kw: object()
        fake_pkg = types.ModuleType("requests.packages")
        fake_pkg_u3 = types.ModuleType("requests.packages.urllib3")
        fake_pkg_u3_util = types.ModuleType("requests.packages.urllib3.util")
        fake_pkg_u3_retry = types.ModuleType("requests.packages.urllib3.util.retry")
        fake_pkg_u3_retry.Retry = lambda **_kw: object()
        fake_urllib3 = types.ModuleType("urllib3")
        fake_urllib3.disable_warnings = lambda *_a, **_kw: None
        fake_urllib3.exceptions = types.SimpleNamespace(InsecureRequestWarning=Warning)

        stubs = {
            "requests": fake_requests,
            "requests.adapters": fake_adapters,
            "requests.packages": fake_pkg,
            "requests.packages.urllib3": fake_pkg_u3,
            "requests.packages.urllib3.util": fake_pkg_u3_util,
            "requests.packages.urllib3.util.retry": fake_pkg_u3_retry,
            "urllib3": fake_urllib3,
        }
        with tempfile.TemporaryDirectory() as tmp:
            (pathlib.Path(tmp) / "pats.json").write_text(
                json.dumps({
                    "DS920+": {
                        "7.2.2-72806-0": {"url": "https://example.invalid/72.pat?tok=1", "sum": "aaaa"},
                        "7.3.0-81180-0": {"url": "https://example.invalid/73.pat", "sum": "bbbb"},
                    }
                }),
                encoding="utf-8",
            )
            buf = io.StringIO()
            with mock.patch.dict(sys.modules, stubs), \
                 mock.patch.dict("os.environ", {"RR_OFFLINE_DATA_DIR": tmp}), \
                 mock.patch.object(fn, "_resolve_and_set_hosts", return_value=True), \
                 mock.patch("sys.stdout", buf):
                _invoke_callback(fn.getpats4mv, "DS920+", "7.2")
            self.assertEqual(
                json.loads(buf.getvalue()),
                {"7.2.2-72806-0": {"url": "https://example.invalid/72.pat", "sum": "aaaa"}},
            )
            # Non-matching version prefix falls back to all valid entries for the model
            buf2 = io.StringIO()
            with mock.patch.dict(sys.modules, stubs), \
                 mock.patch.dict("os.environ", {"RR_OFFLINE_DATA_DIR": tmp}), \
                 mock.patch.object(fn, "_resolve_and_set_hosts", return_value=True), \
                 mock.patch("sys.stdout", buf2):
                _invoke_callback(fn.getpats4mv, "DS920+", "6.2")
            self.assertEqual(set(json.loads(buf2.getvalue()).keys()), {"7.3.0-81180-0", "7.2.2-72806-0"})


if __name__ == "__main__":
    unittest.main()
