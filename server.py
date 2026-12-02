import asyncio
import hashlib
import hmac
import json
import logging
import math
import os
from pathlib import Path
import re
import signal
import tempfile
import time
from urllib.parse import urlsplit

from aiohttp import BasicAuth, ClientError, ClientSession, ClientTimeout, web

from phone import APP, Phone, PhoneError


MAX_APK_BYTES = 100 * 1024 * 1024
KEYS = {"back": 4, "home": 3, "recents": 187, "enter": 66, "delete": 67, "wake": 224}
COMPONENT = re.compile(r"[a-zA-Z0-9_.$]+/[a-zA-Z0-9_.$]+")
PHONE = web.AppKey("phone", Phone)
CATALOG = web.AppKey("catalog", dict)
LOG = logging.getLogger("android")


def error(message, status):
    return web.json_response({"error": message}, status=status)


def access_guard(username, password):
    @web.middleware
    async def guard(request, handler):
        if request.path != "/health":
            try:
                credentials = BasicAuth.decode(request.headers.get("Authorization", ""))
                user_matches = hmac.compare_digest(credentials.login.encode(), username)
                password_matches = hmac.compare_digest(credentials.password.encode(), password)
            except (ValueError, UnicodeError):
                user_matches = password_matches = False
            if not (user_matches and password_matches):
                return web.Response(
                    status=401, text="Sign-in required.",
                    headers={"WWW-Authenticate": 'Basic realm="Android Cloud", charset="UTF-8"',
                             "Cache-Control": "no-store"},
                )
            if request.method == "POST":
                try:
                    origin = urlsplit(request.headers.get("Origin", ""))
                    valid_origin = not origin.netloc or (
                        origin.scheme in {"https", "http"} and origin.netloc.lower() == request.host.lower()
                    )
                except ValueError:
                    valid_origin = False
                if request.headers.get("X-Android-Request") != "1" or not valid_origin:
                    return error("Request rejected.", 403)
        try:
            response = await handler(request)
        except web.HTTPException as exc:
            response = exc
        response.headers["Cache-Control"] = "no-store"
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["Referrer-Policy"] = "no-referrer"
        response.headers["Content-Security-Policy"] = (
            "default-src 'self'; img-src 'self' blob:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
        )
        return response

    return guard


async def health(_request):
    return web.Response(text="ok")


async def status(request):
    device = request.app[PHONE]
    return web.json_response({
        "ready": device.ready.is_set(),
        "width": device.width,
        "height": device.height,
        "deployment": os.environ.get("RAILWAY_DEPLOYMENT_ID"),
        "volume": os.environ.get("RAILWAY_VOLUME_ID") or os.environ.get("RAILWAY_VOLUME_NAME"),
        "persistent": bool(os.environ.get("RAILWAY_VOLUME_MOUNT_PATH")),
        "resourceProblems": device.resource_problems,
        "resourceSeconds": max(0, math.ceil(device.resource_deadline - time.monotonic())) if device.resource_deadline else None,
        "captureMode": device.capture_mode,
        "captureMs": device.capture_ms,
    })


async def screen(request):
    device = request.app[PHONE]
    since = request.query.get('since', '')
    previous = int(since) if len(since) <= 16 and since.isascii() and since.isdigit() else -1
    frame = await device.screen(previous, request.query.get('wait') == '1')
    if frame is None:
        return web.Response(status=204)
    data, content_type, frame_number = frame
    return web.Response(body=data, content_type=content_type, headers={'X-Frame': str(frame_number)})


async def input_action(request):
    device = request.app[PHONE]
    if not device.ready.is_set():
        return error("Android is still starting.", 503)
    if request.content_length is None or request.content_length > 1024:
        return error('Invalid action size.', 400)
    try:
        data = await request.json()
        if not isinstance(data, dict):
            raise ValueError
        action = data.get("action")
        if action in ("tap", "swipe"):
            keys = ("x", "y", "toX", "toY") if action == "swipe" else ("x", "y")
            size = (device.width, device.height)
            if not all(size):
                return error("The screen is not ready yet.", 503)
            coords = []
            for i, key in enumerate(keys):
                value = data[key]
                if type(value) not in (int, float) or not math.isfinite(value) or not 0 <= value <= 1:
                    raise ValueError
                coords.append(round(value * (size[i % 2] - 1)))
            args = ("touchscreen", action, *coords)
            if action == "swipe":
                args += (280,)
        elif action == "key" and isinstance(data.get("key"), str) and data["key"] in KEYS:
            args = ("keyevent", KEYS[data["key"]])
        elif action == "text":
            value = data.get("text")
            if not isinstance(value, str) or not re.fullmatch(r"[ -~]{1,160}", value) or "%s" in value:
                return error("Use up to 160 ASCII characters. Use the Android keyboard for accented characters.", 400)
            args = ("text", value.replace(" ", "%s"))
        else:
            raise ValueError
    except (KeyError, ValueError, TypeError, OverflowError):
        return error("Invalid action.", 400)
    started = time.monotonic()
    try:
        async with device.actions:
            await device.input(*args)
    except (PhoneError, TimeoutError):
        return error("The phone did not respond.", 503)
    finally:
        device.refresh_after_action()
    return web.Response(status=204, headers={'Server-Timing': f'input;dur={(time.monotonic()-started)*1000:.0f}'})


async def list_apps(request):
    device = request.app[PHONE]
    installed = set()
    if device.ready.is_set():
        try:
            result = await device.shell("pm", "list", "packages", timeout=15)
            installed = set(result.decode(errors="replace").splitlines())
        except (PhoneError, TimeoutError):
            return error("The app list is currently unavailable.", 503)
    apps = []
    for key, app in request.app[CATALOG].items():
        apps.append({field: app[field] for field in ("name", "description", "version", "icon")} | {
            "id": key, "installed": f"package:{key}" in installed,
        })
    return web.json_response(apps)


async def save_apk(stream, target):
    digest = hashlib.sha256()
    size = 0
    with target.open("wb") as apk:
        async for chunk in stream.iter_chunked(65536):
            size += len(chunk)
            if size > MAX_APK_BYTES:
                raise ValueError("The maximum APK size is 100 MB.")
            digest.update(chunk)
            apk.write(chunk)
    with target.open("rb") as apk:
        if apk.read(4) != b"PK\x03\x04":
            raise ValueError("The downloaded file is not a valid APK.")
    return digest.hexdigest()


async def install(request):
    device = request.app[PHONE]
    if not device.ready.is_set():
        return error("Android is still starting.", 503)
    catalog_id = request.match_info.get("package")
    entry = request.app[CATALOG].get(catalog_id)
    if catalog_id and not entry:
        return error("App not found.", 404)
    if not catalog_id and request.content_type != "application/vnd.android.package-archive":
        return error("Select an APK file.", 415)
    if request.content_length is not None and request.content_length > MAX_APK_BYTES:
        return error("The maximum APK size is 100 MB.", 413)
    if device.installations.locked():
        return error("An installation is already in progress.", 409)
    async with device.installations:
        with tempfile.TemporaryDirectory(prefix="android-apk-") as temporary:
            target = Path(temporary) / "application.apk"
            try:
                if entry:
                    async with ClientSession(timeout=ClientTimeout(total=70)) as client:
                        async with client.get(entry["url"]) as download:
                            download.raise_for_status()
                            digest = await save_apk(download.content, target)
                    if not hmac.compare_digest(digest, entry["sha256"]):
                        raise ValueError("The F-Droid APK checksum did not match.")
                else:
                    await save_apk(request.content, target)
            except ValueError as exc:
                return error(str(exc), 400)
            except (ClientError, TimeoutError):
                return error("The F-Droid download failed. Try again in a moment.", 502)
            try:
                result = await device.adb("install", "-r", str(target), timeout=80)
                if b"Success" not in result:
                    raise PhoneError("Android package manager did not report success")
                await device.shell("sync", timeout=12)
            except PhoneError as exc:
                detail = re.search(r"INSTALL_[A-Z_]+", str(exc))
                suffix = f" ({detail.group(0)})" if detail else ""
                return error(f"Android rejected this APK{suffix}.", 422)
            except TimeoutError:
                return error("Android did not confirm the installation in time.", 504)
            LOG.info("APK installed: %s", catalog_id or "browser upload")
    return web.json_response({"installed": True})


async def open_app(request):
    device = request.app[PHONE]
    package = request.match_info["package"]
    if package not in request.app[CATALOG]:
        return error("App not found.", 404)
    if not device.ready.is_set():
        return error("Android is still starting.", 503)
    try:
        async with device.actions:
            output = await device.shell(
                "cmd", "package", "resolve-activity", "--brief", "-a", "android.intent.action.MAIN",
                "-c", "android.intent.category.LAUNCHER", package,
            )
            component = output.decode(errors="replace").strip().split("\n")[-1].strip()
            if not COMPONENT.fullmatch(component) or component.split("/")[0] != package:
                return error("Install this app first.", 404)
            await device.shell("am", "start", "--user", 0, "-n", component, timeout=14)
    except (PhoneError, TimeoutError):
        return error("The phone could not open this app.", 503)
    finally:
        device.refresh_after_action()
    return web.Response(status=204)


def application(device, username, password):
    app = web.Application(client_max_size=MAX_APK_BYTES, middlewares=[access_guard(username, password)])
    app[PHONE] = device
    app[CATALOG] = {app["id"]: app for app in json.loads((APP / "catalog.json").read_text())}
    for route, filename in (("/", "index.html"), ("/app.css", "app.css"), ("/app.js", "app.js"), ("/icon.svg", "icon.svg")):
        async def asset(_request, filename=filename):
            return web.Response(body=(APP / "web" / filename).read_bytes(), content_type={
                "index.html": "text/html", "app.css": "text/css", "app.js": "text/javascript", "icon.svg": "image/svg+xml",
            }[filename], charset="UTF-8")
        app.router.add_get(route, asset)
    app.add_routes([
        web.get("/health", health), web.get("/api/status", status), web.get("/api/screen", screen),
        web.post("/api/input", input_action), web.get("/api/apps", list_apps),
        web.post("/api/apps/import", install), web.post("/api/apps/{package}/install", install),
        web.post("/api/apps/{package}/open", open_app),
    ])
    return app


async def main():
    logging.basicConfig(level=logging.INFO, format="%(message)s")
    username = os.environ.get('USERNAME', os.environ.get('ANDROID_USERNAME', 'android'))
    if not re.fullmatch(r'[A-Za-z0-9._-]{1,64}', username):
        raise RuntimeError('USERNAME must use 1–64 letters, numbers, dots, underscores or hyphens')
    password = os.environ.get("ANDROID_ACCESS_PASSWORD", "").encode()
    if len(password) < 12:
        raise RuntimeError("Set ANDROID_ACCESS_PASSWORD to at least 12 characters")
    device = Phone()
    stopping = asyncio.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        asyncio.get_running_loop().add_signal_handler(sig, stopping.set)
    runner = web.AppRunner(application(device, username.encode(), password), access_log=None, shutdown_timeout=3)
    await runner.setup()
    watchers = []
    try:
        await web.TCPSite(runner, "0.0.0.0", int(os.environ.get("PORT", "8080"))).start()
        budget = await device.wait_for_resources(stopping)
        if budget is None:
            return
        await device.start(*budget)
        watchers = [asyncio.create_task(stopping.wait()), asyncio.create_task(device.qemu.wait())]
        await asyncio.wait(watchers, return_when=asyncio.FIRST_COMPLETED)
        if watchers[1].done() and not stopping.is_set():
            raise RuntimeError(f"QEMU stopped: {watchers[1].result()}")
    finally:
        for task in watchers:
            task.cancel()
        await asyncio.gather(*watchers, return_exceptions=True)
        await runner.cleanup()
        await device.stop()


if __name__ == "__main__":
    asyncio.run(main())
