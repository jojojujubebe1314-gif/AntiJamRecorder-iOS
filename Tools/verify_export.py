#!/usr/bin/env python3
"""Verify a 清音录音 iOS evidence ZIP offline with Python 3.9 or newer."""

import argparse
from datetime import datetime
import hashlib
import json
from pathlib import Path
import re
import stat
import sys
import unicodedata
from uuid import UUID
import zipfile


MANIFEST = "evidence.json"
SESSION = "session.json"
INSTRUCTIONS = "怎样核验.txt"
MAX_METADATA_BYTES = 16 * 1024 * 1024
BLOCK_SIZE = 1024 * 1024
FINAL_STATES = {"complete", "recovered", "partial"}
DIGEST = re.compile(r"[0-9a-f]{64}")
UTC_TIME = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z")


class InvalidEvidence(Exception):
    """The archive cannot be read as a recording evidence package."""


def normalized(name):
    return unicodedata.normalize("NFC", name).lower()


def safe_name(name):
    return (
        isinstance(name, str)
        and bool(name)
        and len(name.encode("utf-8")) <= 255
        and not name.startswith(".")
        and all(c not in "/\\:" and unicodedata.category(c) != "Cc" for c in name)
    )


def package_members(archive):
    files = {}
    seen = set()
    for info in archive.infolist():
        path = info.orig_filename.removesuffix("/")
        parts = path.split("/")
        if path == "__MACOSX" or parts[0] == "__MACOSX":
            continue
        if not all(map(safe_name, parts)):
            raise InvalidEvidence(f"压缩包内路径无效：{path!r}")
        if info.is_dir():
            continue
        if stat.S_IFMT(info.external_attr >> 16) not in (0, stat.S_IFREG):
            raise InvalidEvidence(f"压缩包内有非普通文件：{path}")
        key = normalized(path)
        if key in seen:
            raise InvalidEvidence(f"压缩包内文件路径重复：{path}")
        seen.add(key)
        files[path] = info

    manifests = [path for path in files if path.split("/")[-1] == MANIFEST]
    if len(manifests) != 1:
        raise InvalidEvidence("压缩包应有一份 evidence.json。")
    prefix = manifests[0].removesuffix(MANIFEST)
    return {
        path[len(prefix):]: info
        for path, info in files.items()
        if path.startswith(prefix) and "/" not in path[len(prefix):]
    }


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise InvalidEvidence(f"JSON 中字段重复：{key}")
        result[key] = value
    return result


def reject_constant(value):
    raise InvalidEvidence(f"JSON 中有无效数字：{value}")


def read_metadata(archive, info):
    if info.file_size > MAX_METADATA_BYTES:
        raise InvalidEvidence(f"元数据文件过大：{info.filename}")
    with archive.open(info) as stream:
        raw = stream.read(MAX_METADATA_BYTES + 1)
    if len(raw) != info.file_size or len(raw) > MAX_METADATA_BYTES:
        raise InvalidEvidence(f"元数据文件大小无效：{info.filename}")
    return raw


def read_json(raw):
    data = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object, parse_constant=reject_constant)
    if not isinstance(data, dict):
        raise InvalidEvidence("JSON 顶层应为对象。")
    return data


def manifest_entries(manifest):
    version = manifest.get("version")
    if type(version) is not int or version != 1 or manifest.get("timeSource") != "device-clock-only":
        raise InvalidEvidence("存证格式或时间来源无法识别。")
    utc_time = manifest.get("sealedAtUTC")
    if not isinstance(utc_time, str) or not UTC_TIME.fullmatch(utc_time):
        raise InvalidEvidence("设备 UTC 时间格式无效。")
    datetime.strptime(utc_time, "%Y-%m-%dT%H:%M:%S.%fZ")
    recording_id = UUID(manifest["recordingID"])
    state = manifest.get("recordingState")
    if state not in FINAL_STATES:
        raise InvalidEvidence("录音保存状态无法识别。")
    seal_mode = manifest.get("sealMode")
    if seal_mode not in (None, "finalization", "deferred"):
        raise InvalidEvidence("本地存证建立阶段无法识别。")
    files = manifest.get("files")
    if not isinstance(files, list) or not files:
        raise InvalidEvidence("存证缺失文件清单。")

    entries = {}
    seen = {normalized(name) for name in (MANIFEST, INSTRUCTIONS)}
    for entry in files:
        if not isinstance(entry, dict):
            raise InvalidEvidence("存证文件清单条目无效。")
        name = entry.get("fileName")
        if not safe_name(name) or normalized(name) in seen:
            raise InvalidEvidence(f"存证文件名无效或重复：{name!r}")
        seen.add(normalized(name))
        digest = entry.get("digest")
        if digest is not None:
            if not isinstance(digest, dict):
                raise InvalidEvidence(f"摘要记录无效：{name}")
            byte_count = digest.get("byteCount")
            sha256 = digest.get("sha256")
            if (type(byte_count) is not int or not 0 <= byte_count < 2**63
                    or not isinstance(sha256, str) or not DIGEST.fullmatch(sha256)):
                raise InvalidEvidence(f"字节数或摘要无效：{name}")
        entries[name] = digest
    if next(iter(entries)) != SESSION or entries[SESSION] is None:
        raise InvalidEvidence("存证未绑定会话原始记录。")
    return recording_id, state, entries


def digest_member(archive, info):
    digest = hashlib.sha256()
    byte_count = 0
    with archive.open(info) as stream:
        for block in iter(lambda: stream.read(BLOCK_SIZE), b""):
            digest.update(block)
            byte_count += len(block)
    return {"byteCount": byte_count, "sha256": digest.hexdigest()}


def verify_archive(path, expected_manifest=None):
    problems = []
    with zipfile.ZipFile(path) as archive:
        members = package_members(archive)
        manifest_raw = read_metadata(archive, members[MANIFEST])
        manifest_sha256 = hashlib.sha256(manifest_raw).hexdigest()
        manifest = read_json(manifest_raw)
        recording_id, state, entries = manifest_entries(manifest)
        if expected_manifest is not None and expected_manifest != manifest_sha256:
            problems.append("存证记录与另存的 SHA-256 不一致。")
        if len(entries) == 1:
            problems.append("会话没有可核验的音频分段。")

        for name, expected in entries.items():
            if expected is None:
                problems.append(f"创建存证时文件已缺失：{name}")
                continue
            info = members.get(name)
            if info is None:
                problems.append(f"文件缺失：{name}")
                continue
            if info.file_size != expected["byteCount"]:
                problems.append(f"文件大小已变化：{name}")
                continue
            try:
                if name == SESSION:
                    raw = read_metadata(archive, info)
                    observed = {"byteCount": len(raw), "sha256": hashlib.sha256(raw).hexdigest()}
                    if observed == expected:
                        saved = read_json(raw)
                        segment_names = [segment["fileName"] for segment in saved["segments"]]
                        if (UUID(saved["id"]) != recording_id or saved["state"] != state
                                or segment_names != list(entries)[1:]):
                            problems.append("会话信息或分段清单与存证不一致。")
                else:
                    observed = digest_member(archive, info)
                if observed != expected:
                    problems.append(f"文件内容已变化：{name}")
            except (InvalidEvidence, OSError, ValueError, TypeError, KeyError, AttributeError,
                    RecursionError, RuntimeError, zipfile.BadZipFile):
                problems.append(f"文件无法读取或核验：{name}")
    return manifest, manifest_sha256, problems


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path, help="录音导出的存证 ZIP")
    parser.add_argument("--manifest-sha256", type=str.lower, help="另存的可信 evidence.json 摘要")
    args = parser.parse_args(argv)
    if args.manifest_sha256 is not None and not DIGEST.fullmatch(args.manifest_sha256):
        parser.error("--manifest-sha256 需要 64 位十六进制摘要")
    try:
        manifest, sha256, problems = verify_archive(args.archive, args.manifest_sha256)
    except (InvalidEvidence, OSError, ValueError, TypeError, KeyError, AttributeError,
            RecursionError, RuntimeError, zipfile.BadZipFile) as error:
        print(f"无法核验存证包：{error}", file=sys.stderr)
        return 2

    print(f"存证记录 SHA-256：{sha256}")
    print(f"建立存证的设备时间（UTC）：{manifest['sealedAtUTC']}")
    print(f"保存状态：{manifest['recordingState']}")
    print("本地存证使用设备时钟，未取得第三方可信时间戳。")
    if manifest.get("sealMode") == "deferred":
        print(f"缺少录音保存时的本地存证。这份清单于 {manifest['sealedAtUTC']}（设备 UTC）补做，只能从补做时核对文件。")
    elif manifest.get("sealMode") is None:
        print("这份早期清单未记录建立阶段。")
    if manifest["recordingState"] == "partial":
        print("原始会话标记为部分保存，请结合会话事件判断录音范围。")
    if manifest["recordingState"] == "recovered":
        print("这份存证在恢复后生成，记录的是当时可恢复的文件。")
    for problem in problems:
        print(problem, file=sys.stderr)
    print("本地存证核对未通过" if problems else "会话记录和分段文件与本地存证一致")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
