#!/usr/bin/env python3
"""Inspect an iOS .mobileprovision on Windows (no macOS needed).

A .mobileprovision is a CMS-signed blob wrapping a plist. This extracts the
plist and reports the facts that decide whether a profile works for self-signing
and whether App Groups (and therefore the Share Extension) are available.

Usage:
    python scripts/inspect-profile.py path/to/profile.mobileprovision
    python scripts/inspect-profile.py profile.mobileprovision --udid 00008030-...
"""

import argparse
import plistlib
import sys
from datetime import datetime, timezone


def force_utf8() -> None:
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass


def extract_plist(data: bytes) -> bytes:
    start = data.find(b"<?xml")
    if start == -1:
        start = data.find(b"<plist")
    if start == -1:
        raise SystemExit("未在描述文件中找到 plist 段")
    end = data.rfind(b"</plist>")
    if end == -1:
        raise SystemExit("plist 结构不完整")
    return data[start:end + len(b"</plist>")]


def main() -> None:
    force_utf8()
    parser = argparse.ArgumentParser(description="检查 iOS 描述文件的能力与限制")
    parser.add_argument("profile", help="mobileprovision 文件路径")
    parser.add_argument("--udid", help="核对设备 UDID 是否被该描述文件覆盖")
    args = parser.parse_args()

    with open(args.profile, "rb") as handle:
        raw = handle.read()

    try:
        plist = plistlib.loads(extract_plist(raw))
    except Exception as error:  # noqa: BLE001 - surface the real reason
        raise SystemExit(f"解析失败：{error}")

    name = plist.get("Name", "?")
    app_id = plist.get("AppIDName", "?")
    team = plist.get("TeamName", "?")
    expires = plist.get("ExpirationDate")
    entitlements = plist.get("Entitlements") or {}
    groups = entitlements.get("com.apple.security.application-groups") or []
    devices = plist.get("ProvisionedDevices") or []
    provisions_all = bool(plist.get("ProvisionsAllDevices", False))
    get_task_allow = bool(entitlements.get("get-task-allow", False))
    app_identifier = entitlements.get("application-identifier", "?")

    if provisions_all:
        kind = "Enterprise / In-House — 无需 UDID"
    elif devices:
        kind = f"Development 或 Ad-Hoc — 需 UDID（已含 {len(devices)} 台）"
    else:
        kind = "App Store — 不能用于自签安装"

    print(f"名称          : {name}")
    print(f"App ID 名称   : {app_id}")
    print(f"App Identifier: {app_identifier}")
    print(f"团队          : {team}")
    print(f"类型          : {kind}")
    print(f"调试权限      : {'是' if get_task_allow else '否'}")
    print(f"App Groups    : {', '.join(groups) if groups else '无'}")

    if isinstance(expires, datetime):
        # plistlib returns naive datetimes; Apple stores these in UTC.
        if expires.tzinfo is None:
            expires = expires.replace(tzinfo=timezone.utc)
        now = datetime.now(timezone.utc)
        days = (expires - now).days
        print(f"过期时间      : {expires:%Y-%m-%d %H:%M UTC}（剩余 {days} 天）")
        if days < 0:
            print("                -> 已过期，需要重新生成")

    if args.udid:
        target = args.udid.strip().upper()
        if provisions_all:
            print("UDID 检查     : 企业证书无需 UDID")
        elif target in {d.upper() for d in devices}:
            print("UDID 检查     : 在列表中 ✓")
        else:
            print("UDID 检查     : 不在列表中 ✗（安装会失败）")

    print()
    if groups:
        print("结论：该描述文件支持 App Groups，可以启用 Share Extension。")
        print("      启用前确认 App Group 名称与以下三处一致：")
        print("        - Persistence.appGroupID")
        print("        - R2Client.entitlements / ShareExtension.entitlements")
        print("        - 开发者后台的 App Group 标识")
    else:
        print("结论：该描述文件不含 App Groups。")
        print("      第三方文件分享请使用 Document Types 路径（工程已内置并启用）。")


if __name__ == "__main__":
    main()
