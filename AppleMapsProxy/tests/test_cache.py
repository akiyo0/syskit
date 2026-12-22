import json
import os
import stat
import struct
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

import cache_lab
from cache_lab import encode_varint, fields, manifest_url, validate_resources, wrap_manifest


def field(number, payload):
    return encode_varint((number << 3) | 2) + encode_varint(len(payload)) + payload


def fixed64(number, value):
    return encode_varint((number << 3) | 1) + struct.pack("<d", value)


def resources(country):
    return field(2, b" ".join(cache_lab.REGIONS[country]) + b" " + country.encode() + b"x" * 10000)


def metadata(url):
    return fixed64(1, 1234567890.0) + field(3, url)


def original():
    url = b"https://gspe35-ssl.ls.apple.com/geo_manifest/dynamic/config?country_code=JP"
    return field(1, b"original") + field(3, b"opaque-apple-extension") + field(2, metadata(url))


class CacheTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.state, self.cache = Path(directory.name, "state"), Path(directory.name, "cache")
        self.state.mkdir()
        self.cache.mkdir()
        self.files = {cache_lab.FILES[0]: original(), cache_lab.FILES[1]: b"original active group"}
        for name, data in self.files.items():
            (self.cache / name).write_bytes(data)
        patches = [
            patch.multiple(cache_lab, STATE=self.state, CACHE=self.cache, SESSION=self.state / "session.json"),
            patch.object(cache_lab, "stop_processes"),
            patch.object(cache_lab.subprocess, "Popen"),
            patch.object(cache_lab, "download", side_effect=lambda country, _: resources(country)),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        self.addCleanup(lambda: [cache_lab.set_immutable(self.cache / n, False) for n in cache_lab.FILES])

    def locked(self, name):
        return bool(os.stat(self.cache / name).st_flags & stat.UF_IMMUTABLE)

    def session(self):
        return json.loads((self.state / "session.json").read_text())

    def test_wrap_keeps_metadata_and_unknown_fields_and_rejects_wrong_region(self):
        for country in cache_lab.REGIONS:
            after = wrap_manifest(original(), resources(country), country)
            self.assertEqual(manifest_url(original()), manifest_url(after))
            self.assertEqual([raw for n, _, _, raw in fields(original()) if n == 3], [raw for n, _, _, raw in fields(after) if n == 3])
            self.assertEqual([data for n, _, data, _ in fields(after) if n == 1], [resources(country)])
            before_meta = [data for n, w, data, _ in fields(original()) if n == 2 and w == 2][0]
            after_meta = [data for n, w, data, _ in fields(after) if n == 2 and w == 2][0]
            self.assertEqual([raw for n, _, _, raw in fields(before_meta) if n != 1], [raw for n, _, _, raw in fields(after_meta) if n != 1])
            stamped = [struct.unpack("<d", data)[0] for n, w, data, _ in fields(after_meta) if n == 1 and w == 1][0]
            self.assertGreater(stamped, 1234567890.0)
            self.assertLessEqual(stamped, time.time())
        with self.assertRaises(ValueError):
            wrap_manifest(field(1, b"original") + field(2, field(3, b"https://gspe35-ssl.ls.apple.com/geo_manifest/dynamic/config?country_code=JP")), resources("CN"), "CN")
        with self.assertRaises(ValueError):
            validate_resources(resources("CN"), "KR")
        with self.assertRaises(ValueError):
            validate_resources(resources("KR"), "CN")
        with self.assertRaises(ValueError):
            validate_resources(b"x" * 20000, "XX")

    def test_truncated_protobuf_is_rejected(self):
        for data in (b"\x0a\x7fshort", b"\x00", b"\x0f", b"\x0a\x80"):
            with self.subTest(data=data), self.assertRaises(ValueError):
                list(fields(data))

    def test_switching_region_always_starts_from_the_pristine_cache(self):
        cache_lab.apply("CN", 300)
        self.assertIn(cache_lab.REGIONS["CN"][0], (self.cache / cache_lab.FILES[0]).read_bytes())
        cn_session = self.session()["id"]
        cache_lab.apply("KR", 300)
        session = self.session()
        self.assertEqual(session["country"], "KR")
        patched = (self.cache / cache_lab.FILES[0]).read_bytes()
        self.assertIn(cache_lab.REGIONS["KR"][0], patched)
        self.assertNotIn(cache_lab.REGIONS["CN"][0], patched)
        self.assertEqual((self.state / session["id"] / cache_lab.FILES[0]).read_bytes(), self.files[cache_lab.FILES[0]])
        self.assertEqual((self.state / cn_session / cache_lab.FILES[0]).read_bytes(), self.files[cache_lab.FILES[0]])

    def test_restore_recovers_exact_bytes_and_retains_backup(self):
        cache_lab.apply("KR", 300)
        self.assertTrue(self.locked(cache_lab.FILES[0]))  # Lease lock keeps geod from rewriting the manifest.
        session_id = self.session()["id"]
        cache_lab.restore()
        self.assertFalse(self.locked(cache_lab.FILES[0]))
        for name, data in self.files.items():
            self.assertEqual((self.cache / name).read_bytes(), data)
            self.assertEqual((self.state / session_id / name).read_bytes(), data)
        self.assertFalse(self.session()["active"])

    def test_wrong_download_stops_before_closing_anything(self):
        with patch.object(cache_lab, "download", side_effect=ValueError("wrong region")):
            with self.assertRaises(ValueError):
                cache_lab.apply("KR", 300)
        cache_lab.stop_processes.assert_not_called()
        self.assertFalse((self.state / "session.json").exists())

    def test_damaged_backup_prevents_any_restore_write_or_process_stop(self):
        cache_lab.apply("CN", 300)
        session_id = self.session()["id"]
        (self.state / session_id / cache_lab.FILES[0]).write_bytes(b"damaged")
        cache_lab.stop_processes.reset_mock()
        patched = (self.cache / cache_lab.FILES[0]).read_bytes()
        with self.assertRaises(RuntimeError):
            cache_lab.restore()
        cache_lab.stop_processes.assert_not_called()
        self.assertEqual((self.cache / cache_lab.FILES[0]).read_bytes(), patched)


if __name__ == "__main__":
    unittest.main()
