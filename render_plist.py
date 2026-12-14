#!/usr/bin/env python3
"""Render Info.plist files for direct distribution or App Store builds.

Two modes:
  - Generated (default): build the plist from catapult.toml fields.
  - Passthrough: `[plist] template = "Info.plist"` — read the app's committed
    plist as the base, inject version + signing/sparkle/appstore keys, and
    preserve every other key (document types, UTI declarations, etc.).

`--base <plist>` instead merges catapult.toml's keys into a plist another tool
wrote, such as the one jpackage puts in a Compose desktop app.

Usage:
  render_plist.py <config> --kind direct|appstore|resource \\
                  --version <v> --build-number <n> [--base <plist>] [--out <path>]
"""

import argparse
import os
import plistlib
import sys

from parse_config import load_config


def xml_escape(s: str) -> str:
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")


def sparkle_public_key(cfg: dict, kind: str) -> str:
    """SPARKLE_PUBLIC_KEY when the plist gets a Sparkle feed, else "". Only a dev.sh build may go without it."""
    if kind != "direct" or "sparkle" not in cfg:
        return ""
    public_key = os.environ.get("SPARKLE_PUBLIC_KEY", "")
    if not public_key:
        if not os.environ.get("CATAPULT_DEV_CONFIG"):
            sys.exit("error: SPARKLE_PUBLIC_KEY is required when [sparkle] is set in catapult.toml")
        print(
            "⚠️  SPARKLE_PUBLIC_KEY is not set, so this development build has no update feed",
            file=sys.stderr,
        )
    return public_key


def env_values(cfg: dict) -> dict:
    """Info.plist keys taken from the environment, so a value like an API key
    reaches the built app without being committed. `[plist.env]` maps each key
    to the variable that holds it, and a missing variable stops the build."""
    values = {}
    for key, var in (cfg.get("plist", {}).get("env", {}) or {}).items():
        value = os.environ.get(var, "")
        if not value:
            sys.exit(f"error: {var} is required by [plist.env] in catapult.toml")
        values[key] = value
    return values


def render_resource(cfg: dict, version: str) -> str:
    app = cfg["app"]
    return f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>{xml_escape(app["bundle_id"])}.resources</string>
    <key>CFBundleName</key>
    <string>{xml_escape(app["name"])}_{xml_escape(cfg["build"]["swift_target"])}</string>
    <key>CFBundlePackageType</key>
    <string>BNDL</string>
    <key>CFBundleShortVersionString</key>
    <string>{xml_escape(version)}</string>
    <key>CFBundleVersion</key>
    <string>{xml_escape(version)}</string>
</dict>
</plist>
"""


def structure(value) -> list[str]:
    """An array or table from [plist.extras] as the plist lines that hold it, like the document types an app opens."""
    inner = plistlib.dumps(value, sort_keys=False).decode().splitlines()[3:-1]
    return ["    " + line.replace("\t", "    ") for line in inner]


def render_generated(cfg: dict, kind: str, version: str, build_number: str) -> str:
    app = cfg["app"]
    name = app["name"]
    bundle_id = app["bundle_id"]
    min_macos = app["min_macos"]
    category = app.get("category", "")

    lines = [
        '<?xml version="1.0" encoding="UTF-8"?>',
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
        '<plist version="1.0">',
        "<dict>",
        "    <key>CFBundleExecutable</key>",
        f"    <string>{xml_escape(cfg.get('build', {}).get('executable', name))}</string>",
        "    <key>CFBundleIdentifier</key>",
        f"    <string>{xml_escape(bundle_id)}</string>",
        "    <key>CFBundleName</key>",
        f"    <string>{xml_escape(name)}</string>",
        "    <key>CFBundlePackageType</key>",
        "    <string>APPL</string>",
        "    <key>CFBundleShortVersionString</key>",
        f"    <string>{xml_escape(version)}</string>",
        "    <key>CFBundleVersion</key>",
        f"    <string>{xml_escape(build_number)}</string>",
        "    <key>CFBundleIconFile</key>",
        "    <string>AppIcon</string>",
        "    <key>LSMinimumSystemVersion</key>",
        f"    <string>{xml_escape(min_macos)}</string>",
        "    <key>NSHighResolutionCapable</key>",
        "    <true/>",
    ]

    if category and kind == "appstore":
        lines += [
            "    <key>LSApplicationCategoryType</key>",
            f"    <string>{xml_escape(category)}</string>",
        ]

    usage = cfg.get("plist", {}).get("usage_descriptions", {}) or {}
    for k, v in usage.items():
        lines += [
            f"    <key>{xml_escape(k)}</key>",
            f"    <string>{xml_escape(str(v))}</string>",
        ]

    public_key = sparkle_public_key(cfg, kind)
    if public_key:
        feed_url = cfg["sparkle"]["feed_url"]
        lines += [
            "    <key>SUFeedURL</key>",
            f"    <string>{xml_escape(feed_url)}</string>",
            "    <key>SUPublicEDKey</key>",
            f"    <string>{xml_escape(public_key)}</string>",
        ]

    if kind == "appstore":
        non_exempt = cfg.get("appstore", {}).get("non_exempt_encryption", False)
        lines += [
            "    <key>ITSAppUsesNonExemptEncryption</key>",
            f"    <{'true' if non_exempt else 'false'}/>",
        ]

    extras = cfg.get("plist", {}).get("extras", {}) or {}
    for k, v in extras.items():
        lines.append(f"    <key>{xml_escape(k)}</key>")
        if isinstance(v, bool):
            lines.append(f"    <{'true' if v else 'false'}/>")
        elif isinstance(v, (list, dict)):
            lines += structure(v)
        elif isinstance(v, int):
            lines.append(f"    <integer>{v}</integer>")
        else:
            lines.append(f"    <string>{xml_escape(str(v))}</string>")

    for k, v in env_values(cfg).items():
        lines += [
            f"    <key>{xml_escape(k)}</key>",
            f"    <string>{xml_escape(v)}</string>",
        ]

    lines += ["</dict>", "</plist>", ""]
    return "\n".join(lines)


def render_passthrough(
    cfg: dict, kind: str, version: str, build_number: str, template_path: str, app_root: str
) -> str:
    """Read template plist, inject dynamic keys, write back as XML.

    Only the keys that *must* change per build are written; everything else in
    the template (document types, UTI declarations, custom Info.plist keys)
    is preserved as-is.
    """
    full_template_path = (
        template_path if os.path.isabs(template_path) else os.path.join(app_root, template_path)
    )
    with open(full_template_path, "rb") as f:
        plist = plistlib.load(f)

    return inject(plist, cfg, kind, version, build_number)


def render_base(cfg: dict, kind: str, version: str, build_number: str, base_path: str) -> str:
    """Layer usage descriptions, extras and min_macos onto a tool-written plist, then the per-build keys."""
    with open(base_path, "rb") as f:
        plist = plistlib.load(f)

    declared = cfg.get("plist", {})
    for k, v in (declared.get("usage_descriptions", {}) or {}).items():
        plist[k] = str(v)
    # Coerced like the generated plist, so booleans, integers, arrays and tables keep their type and the rest become strings.
    for k, v in (declared.get("extras", {}) or {}).items():
        plist[k] = v if isinstance(v, (bool, int, list, dict)) else str(v)
    if cfg.get("app", {}).get("min_macos"):
        plist["LSMinimumSystemVersion"] = cfg["app"]["min_macos"]

    return inject(plist, cfg, kind, version, build_number)


def inject(plist: dict, cfg: dict, kind: str, version: str, build_number: str) -> str:
    """Write the keys that change per build into a loaded plist and serialize it."""
    plist["CFBundleShortVersionString"] = version
    plist["CFBundleVersion"] = build_number

    if kind == "appstore":
        for k in list(plist.keys()):
            if k.startswith("SU") and k[2:3].isupper():
                del plist[k]
        if "appstore" in cfg:
            plist["ITSAppUsesNonExemptEncryption"] = cfg["appstore"].get(
                "non_exempt_encryption", False
            )
        if cfg.get("app", {}).get("category"):
            plist["LSApplicationCategoryType"] = cfg["app"]["category"]

    public_key = sparkle_public_key(cfg, kind)
    if public_key:
        plist["SUFeedURL"] = cfg["sparkle"]["feed_url"]
        plist["SUPublicEDKey"] = public_key

    plist.update(env_values(cfg))

    return plistlib.dumps(plist).decode("utf-8")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("config")
    p.add_argument("--kind", required=True, choices=["direct", "appstore", "resource"])
    p.add_argument("--version", required=True)
    p.add_argument("--build-number", default="")
    p.add_argument("--base")
    p.add_argument("--out")
    args = p.parse_args()

    cfg = load_config(args.config, os.environ.get("CATAPULT_TARGET"))

    build_number = args.build_number or args.version
    app_root = os.environ.get("CATAPULT_APP_ROOT") or os.path.dirname(os.path.abspath(args.config))

    if args.kind == "resource":
        content = render_resource(cfg, args.version)
    elif args.base:
        content = render_base(cfg, args.kind, args.version, build_number, args.base)
    else:
        template = cfg.get("plist", {}).get("template")
        if template:
            content = render_passthrough(
                cfg, args.kind, args.version, build_number, template, app_root
            )
        else:
            content = render_generated(cfg, args.kind, args.version, build_number)

    if args.out:
        with open(args.out, "w") as f:
            f.write(content)
    else:
        sys.stdout.write(content)


if __name__ == "__main__":
    main()
