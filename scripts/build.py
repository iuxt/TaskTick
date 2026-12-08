#!/usr/bin/env python3
'''exec' python3 "$0" "$@" # '''
# The first line of code also lets callers run this file with bash.

import argparse
from datetime import datetime
from html.parser import HTMLParser
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from urllib.parse import unquote, urljoin, urlsplit


ROOT = Path(__file__).resolve().parents[1]
VERSION_SCRIPT = ROOT / "scripts/version.py"
DEFAULT_IMAGE = "registry.cn-hangzhou.aliyuncs.com/iuxt/tasktick"
SITE_BASE = "https://iuxt.github.io/TaskTick/"
SITE_OUTPUT = ROOT / "website/public"
INSTALL_ROOT = Path("/Applications")


def run(*command, env=None):
    subprocess.run(command, cwd=ROOT, env=env, check=True)


def output(*command, env=None):
    return subprocess.check_output(command, cwd=ROOT, env=env, text=True).strip()


def project_version(check):
    script = (sys.executable, VERSION_SCRIPT)
    if check:
        run(*script, "check")
    return output(*script, "get")


def local_platform():
    platform = output("docker", "info", "--format", "{{.OSType}}/{{.Architecture}}")
    aliases = {"linux/aarch64": "linux/arm64", "linux/x86_64": "linux/amd64"}
    return aliases.get(platform, platform)


def docker_build(version, args):
    platforms = args.platform
    if platforms is None:
        platforms = "linux/amd64,linux/arm64" if args.push else local_platform()
    print(f"Building TaskTick {version} for {platforms}", flush=True)
    run(
        "docker", "buildx", "build",
        "--file", "website/Dockerfile",
        "--platform", platforms,
        "--build-arg", f"VERSION={version}",
        "--tag", f"{args.image_prefix.rstrip('/')}:{version}",
        "--push" if args.push else "--load",
        ".",
    )


def package_app(bundle, binary_dir, version, build_number):
    contents = bundle / "Contents"
    executable = contents / "MacOS/TaskTick"
    executable.parent.mkdir(parents=True)
    resources = contents / "Resources"
    resources.mkdir()
    shutil.copy2(binary_dir / "TaskTickApp", executable)
    shutil.copy2(ROOT / "Sources/Resources/AppIcon.icns", resources)
    for resource_bundle in binary_dir.glob("*.bundle"):
        shutil.copytree(resource_bundle, resources / resource_bundle.name, symlinks=True)
    info = {
        "CFBundleName": "TaskTick",
        "CFBundleDisplayName": "TaskTick",
        "CFBundleIdentifier": "com.iuxt.TaskTick",
        "CFBundleVersion": build_number,
        "CFBundleShortVersionString": version,
        "CFBundlePackageType": "APPL",
        "CFBundleExecutable": "TaskTick",
        "CFBundleIconFile": "AppIcon",
        "CFBundleDevelopmentRegion": "en",
        "CFBundleInfoDictionaryVersion": "6.0",
        "LSMinimumSystemVersion": "14.0",
        "LSApplicationCategoryType": "public.app-category.developer-tools",
        "NSPrincipalClass": "NSApplication",
        "NSSupportsAutomaticTermination": True,
        "NSSupportsSuddenTermination": False,
        "LSUIElement": False,
        "CFBundleLocalizations": ["en", "zh-Hans"],
    }
    with (contents / "Info.plist").open("wb") as plist:
        plistlib.dump(info, plist)


def build_macos_app(bundle, build_dir, version, build_number, *, arch=None, identity=None, env=None):
    command = ["swift", "build", "--configuration", "release", "--product", "TaskTickApp",
               "--build-path", build_dir]
    if arch:
        command.extend(("--arch", arch))
    run(*command, env=env)
    binary_dir = Path(output(*command, "--show-bin-path", env=env))
    package_app(bundle, binary_dir, version, build_number)

    signing_options = ("--options", "runtime", "--timestamp") if identity else ()
    run("codesign", "--force", "--deep", *signing_options, "--sign", identity or "-", bundle)
    run("codesign", "--verify", "--deep", "--strict", bundle)


def stop_local_app():
    # SIGTERM lets the app shut down child processes and save before replacement.
    match = ("-x", "-u", str(os.geteuid()), "TaskTick|TaskTickApp")
    stopped = subprocess.run(("pkill", "-TERM", *match), cwd=ROOT).returncode
    if stopped == 1:
        return
    if stopped:
        raise OSError("Could not stop the running TaskTick app")

    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        running = subprocess.run(("pgrep", *match), cwd=ROOT, stdout=subprocess.DEVNULL).returncode
        if running == 1:
            return
        if running:
            raise OSError("Could not check whether TaskTick has stopped")
        time.sleep(0.1)
    raise OSError("TaskTick did not stop within 15 seconds")


def install_app(bundle):
    destination = INSTALL_ROOT / "TaskTick.app"
    admin = () if os.access(INSTALL_ROOT, os.W_OK) else ("sudo",)
    if admin:
        run(*admin, "-v")

    staging = Path(output(*admin, "mktemp", "-d", INSTALL_ROOT / ".TaskTick-install.XXXXXX"))
    staged_app = staging / destination.name
    backup = staging / "Previous.app"
    keep_backup = False
    try:
        run(*admin, "chmod", "755", staging)
        run(*admin, "ditto", bundle, staged_app)
        run("codesign", "--verify", "--deep", "--strict", staged_app)
        stop_local_app()
        if os.path.lexists(destination):
            run(*admin, "mv", destination, backup)
        run(*admin, "mv", staged_app, destination)
    except BaseException:
        if os.path.lexists(backup):
            try:
                if os.path.lexists(destination):
                    raise OSError(f"Installation path is occupied: {destination}")
                run(*admin, "mv", backup, destination)
            except (OSError, subprocess.CalledProcessError) as error:
                keep_backup = True
                raise OSError(f"Could not restore the previous app. Backup: {backup}") from error
        raise
    finally:
        if not keep_backup:
            if admin:
                run(*admin, "rm", "-rf", staging)
            else:
                shutil.rmtree(staging)
    return destination


def macos_install(version):
    if sys.platform != "darwin":
        raise ValueError("Installing TaskTick requires macOS and Xcode")
    with tempfile.TemporaryDirectory(prefix="tasktick-install-") as temporary:
        work = Path(temporary)
        scratch = work / "tmp"
        scratch.mkdir()
        env = {**os.environ, "TMPDIR": str(scratch)}
        bundle = work / "TaskTick.app"
        build_macos_app(bundle, work / "build", version, datetime.now().strftime("%Y%m%d%H%M%S"), env=env)
        destination = install_app(bundle)
    run("open", destination)
    print(f"Installed and opened {destination}")


def signing_credentials():
    identity = os.environ.get("DEVELOPER_ID_APPLICATION")
    if not identity:
        identities = output("security", "find-identity", "-v", "-p", "codesigning")
        match = re.search(r'"(Developer ID Application:[^"]+)"', identities)
        if not match:
            raise ValueError("Developer ID Application certificate is missing; use --ad-hoc for ad-hoc signing")
        identity = match[1]

    profile = os.environ.get("APPLE_NOTARY_KEYCHAIN_PROFILE")
    if profile:
        return identity, ["--keychain-profile", profile]

    auth = []
    for name, option in (("APPLE_ID", "--apple-id"), ("APPLE_TEAM_ID", "--team-id"),
                         ("APPLE_APP_PASSWORD", "--password")):
        value = os.environ.get(name)
        if not value:
            raise ValueError(f"Set {name} or APPLE_NOTARY_KEYCHAIN_PROFILE for notarization")
        auth.extend((option, value))
    return identity, auth


def notarize(artifact, staple_target, auth, *assessment):
    run("xcrun", "notarytool", "submit", artifact, *auth, "--wait")
    run("xcrun", "stapler", "staple", staple_target)
    run("xcrun", "stapler", "validate", staple_target)
    run("spctl", "--assess", *assessment, staple_target)


def macos_release(version, ad_hoc):
    if sys.platform != "darwin":
        raise ValueError("macOS release builds require macOS and Xcode")
    identity, auth = (None, []) if ad_hoc else signing_credentials()
    build_number = datetime.now().strftime("%Y%m%d%H%M")
    release_dir = ROOT / ".release"
    release_dir.mkdir(exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="package-", dir=release_dir) as temporary:
        staging = Path(temporary)
        for arch in ("arm64", "x86_64"):
            bundle = staging / arch / "TaskTick.app"
            build_macos_app(bundle, release_dir / arch / "build", version, build_number, arch=arch, identity=identity)
            if identity:
                archive = staging / f"notarization-{arch}.zip"
                run("ditto", "-c", "-k", "--keepParent", bundle, archive)
                notarize(archive, bundle, auth, "--type", "execute", "--verbose=2")

            (bundle.parent / "Applications").symlink_to("/Applications")
            dmg = staging / f"TaskTick-{version}-{arch}.dmg"
            run("hdiutil", "create", "-volname", "TaskTick", "-srcfolder", bundle.parent,
                "-format", "UDZO", dmg, "-quiet")
            if identity:
                run("codesign", "--force", "--timestamp", "--sign", identity, dmg)
                notarize(dmg, dmg, auth, "--type", "open", "--context", "context:primary-signature", "--verbose=2")

        for dmg in sorted(staging.glob("*.dmg")):
            print(dmg.replace(release_dir / dmg.name))


class Page(HTMLParser):
    def __init__(self, source):
        super().__init__()
        self.links = []
        self.ids = set()
        self.h1s = 0
        self.feed(source.read_text())

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if 'id' in attrs:
            self.ids.add(attrs['id'])
        self.h1s += tag == 'h1'
        for attr in ('href', 'src'):
            if attrs.get(attr):
                self.links.append(attrs[attr])


def check_website():
    errors = []
    for name in ('index.html', 'en/index.html', '404.html', 'guide/index.html', 'icon.png', 'sitemap.xml', 'robots.txt'):
        if not (SITE_OUTPUT / name).is_file():
            errors.append(f'Missing output: {name}')
    # The retained multilingual guide is checked for local links as well.
    pages = {p: Page(p) for p in SITE_OUTPUT.rglob('*.html')}
    for source, page in pages.items():
        if source.relative_to(SITE_OUTPUT).as_posix() in ('index.html', 'en/index.html') and page.h1s != 1:
            errors.append(f'{source}: expected exactly one h1')
        source_url = urljoin(SITE_BASE, source.relative_to(SITE_OUTPUT).as_posix())
        for link in page.links:
            target = urlsplit(urljoin(source_url, link))
            if target.netloc != 'iuxt.github.io':
                continue
            if not target.path.startswith('/TaskTick/'):
                errors.append(f'{source.name}: link escapes project path: {link}')
                continue
            local = SITE_OUTPUT / unquote(target.path.removeprefix('/TaskTick/'))
            if local.is_dir():
                local /= 'index.html'
            if not local.is_file():
                errors.append(f'{source.name}: broken local link: {link}')
            elif target.fragment and local in pages and unquote(target.fragment) not in pages[local].ids:
                errors.append(f'{source.name}: missing anchor: {link}')
    if errors:
        raise ValueError('\n'.join(errors))
    print(f'Website checks passed: {len(pages)} HTML files, local assets, and anchors.')


def main():
    parser = argparse.ArgumentParser(description="Build the TaskTick website image or macOS release artifacts.")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--macos-release", action="store_true", help="build DMGs for both macOS architectures")
    modes.add_argument("--install-macos", action="store_true", help="build, install, and open TaskTick on this Mac")
    modes.add_argument("--check-website", action="store_true", help="validate the generated Hugo website")
    parser.add_argument("--push", action="store_true", help="push the website image to the registry")
    parser.add_argument("--platform", metavar="LIST", help="comma-separated Docker target platforms")
    parser.add_argument("--image-prefix", metavar="P", default=DEFAULT_IMAGE,
                        help=f"image repository without a tag (default: {DEFAULT_IMAGE})")
    parser.add_argument("--no-check", action="store_true", help="skip version consistency checks")
    parser.add_argument("--ad-hoc", action="store_true", help="use ad-hoc signing for macOS release artifacts")
    args = parser.parse_args()
    if args.ad_hoc and not args.macos_release:
        parser.error("--ad-hoc requires --macos-release")
    if (args.macos_release or args.install_macos or args.check_website) and (
        args.push or args.platform is not None or args.image_prefix != DEFAULT_IMAGE
    ):
        parser.error("--push, --platform and --image-prefix apply to Docker builds")

    try:
        version = project_version(check=not args.no_check)
        if args.check_website:
            check_website()
        elif args.macos_release:
            macos_release(version, args.ad_hoc)
        elif args.install_macos:
            macos_install(version)
        else:
            docker_build(version, args)
        return 0
    except subprocess.CalledProcessError as error:
        return error.returncode
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    sys.exit(main())
