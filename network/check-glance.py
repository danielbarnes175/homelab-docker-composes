"""Probe Glance's local app URLs from the server, without following redirects."""
import re
import subprocess
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import urlsplit

glance = Path(__file__).resolve().parents[1] / "apps/glance"
addresses = dict(re.findall(r"^(LAN_IP|TAILSCALE_IP)=([\d.]+)$",
                            (glance / ".env").read_text(), re.M))


def targets():
    for page, key in (("lan", "LAN_IP"), ("tailscale", "TAILSCALE_IP"), ("home", None)):
        config = (glance / f"config/{page}.yml").read_text()
        for url in re.findall(r'^\s*url:\s*"?([^"\s]+)', config, re.M):
            if key:
                token = "${" + key + "}"
                if token in url:
                    yield page, url.replace(token, addresses[key])
            elif urlsplit(url).hostname and ".lan." in urlsplit(url).hostname:
                yield "npm", url


def probe(target):
    page, url = target
    host = urlsplit(url)
    args = ["curl", "-qs", "--noproxy", "*", "-m", "6", "-o", "/dev/null", "-w", "%{http_code}"]
    if page == "npm":
        args += ["--resolve", f"{host.hostname}:443:{addresses['LAN_IP']}"]
    else:
        args += ["-k"]  # IP endpoints may use self-signed certificates.
    result = subprocess.run(args + [url], capture_output=True, text=True)
    code = result.stdout
    ok = result.returncode == 0 and (code.startswith(("2", "3")) or code in ("401", "403", "409"))
    print(page, host.netloc, code, "" if ok else "CHECK")
    return ok


if __name__ == "__main__":
    with ThreadPoolExecutor(8) as pool:
        results = list(pool.map(probe, targets()))
    print(f"{sum(results)}/{len(results)} endpoints responded as expected")
    raise SystemExit(not results or not all(results))
