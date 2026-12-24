"""The Mac plist is the neutral version source for both apps and release metadata."""

from pathlib import Path
import plistlib
import re


def load_version(root: Path) -> tuple[str, str]:
    """Validate Apple-style version/build fields before generating or packaging."""
    info = plistlib.loads((root / "script/MacInfo.plist").read_bytes())
    return version_values(info)


def version_values(info: object) -> tuple[str, str]:
    """Validate the same fields in a source plist or an actual built bundle."""
    if not isinstance(info, dict):
        raise ValueError("Release version metadata must be a dictionary")
    version = info.get("CFBundleShortVersionString")
    build = info.get("CFBundleVersion")
    if not isinstance(version, str) or re.fullmatch(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)", version) is None:
        raise ValueError("Release version must contain three numeric components")
    if not isinstance(build, str) or re.fullmatch(r"[1-9][0-9]*", build) is None:
        raise ValueError("Release build must be a positive integer string")
    return version, build
