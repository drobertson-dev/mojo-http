"""Record a real, local Chromium tile race. Only used when replacing the fixture."""

from base64 import b64encode
from contextlib import ExitStack
from datetime import datetime, timezone
from functools import partial
from hashlib import sha256
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading

from playwright.sync_api import sync_playwright


def output(*cmd, data=None):
    return subprocess.check_output(cmd, input=data)


def stop(process):
    process.terminate()
    process.wait(timeout=12)


def main():
    output("node", "site/scripts/tiles.mjs")
    with ExitStack() as stack:
        temp = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        key, cert = temp / "demo.key", temp / "demo.crt"
        output("openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
               "-nodes", "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=localhost",
               "-addext", "subjectAltName=IP:127.0.0.1")
        public = output("openssl", "x509", "-in", cert, "-pubkey", "-noout")
        spki = output("openssl", "pkey", "-pubin", "-outform", "der", data=public)
        pin = b64encode(sha256(spki).digest()).decode()
        origins = []
        for mode in ["h1", "h2", "h3"]:
            server = subprocess.Popen(
                ["build/docs_race", mode, "0", "build/tiles", cert, key],
                text=True, stdout=subprocess.PIPE,
                env={**os.environ, "PREVIEW_HOST": "127.0.0.1"},
            )
            stack.callback(stop, server)
            port = int(server.stdout.readline().split("port ")[1].split()[0])
            origins.append(f"https://127.0.0.1:{port}")

        # Run the site's actual browser code on a clean page. Only expose
        # the JS module to the page. The ephemeral key stays outside this root.
        folder = temp / "client"
        folder.mkdir()
        shutil.copy("site/app/utils/race.js", folder)
        (folder / "index.html").write_text("<!doctype html><title>Race recorder</title><link rel=icon href=data:,>")
        http = stack.enter_context(ThreadingHTTPServer(
            ("127.0.0.1", 0), partial(SimpleHTTPRequestHandler, directory=str(folder))))
        threading.Thread(target=http.serve_forever, daemon=True).start()
        stack.callback(http.shutdown)
        pw = stack.enter_context(sync_playwright())
        browser = pw.chromium.launch(
            executable_path=shutil.which("chromium"), headless=True,
            args=["--enable-quic", "--origin-to-force-quic-on=" + origins[2].split("//")[1],
                  "--ignore-certificate-errors-spki-list=" + pin])
        stack.callback(browser.close)
        page = browser.new_page()
        page.goto(f"http://127.0.0.1:{http.server_port}")
        result = page.evaluate("""async origins => {
          const { runRace, tiles, protocols } = await import('/race.js')
          const run = await runRace(origins, AbortSignal.timeout(20000), () => {}, () => {})
          return run.map(({ arrivals, error }, i) => {
            if (error || new Set(arrivals.map(([id]) => id)).size !== tiles)
              throw new Error(protocols[i] + ': ' + (error || 'Incomplete run'))
            return { protocol: protocols[i], arrivals }
          })
        }""", origins)
        data = dict(date=datetime.now(timezone.utc).date().isoformat(), browser=browser.version,
                    build=output("git", "rev-parse", "--short", "HEAD").decode().strip(), lanes=result)
        print("Verified all browser and server protocols", [r["arrivals"][-1][1] for r in result])
        # Keep each [tile, milliseconds] pair on a single line for review.
        text = re.sub(r"\[\s+(\d+),\s+([0-9.]+)\s+\]", r"[\1, \2]", json.dumps(data, indent=2))
        Path("site/app/race.json").write_text(text + "\n")


if __name__ == "__main__":
    main()
