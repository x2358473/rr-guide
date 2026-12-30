# -*- coding: utf-8 -*-
#
# Copyright (C) 2022 Ing <https://github.com/wjz304>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#
# This script is a CLI to RR.
#
# # Backup the original python3 executable.
# sudo mv -f "$(realpath $(which python3))/EXTERNALLY-MANAGED" "$(realpath $(which python3))/EXTERNALLY-MANAGED.bak" 2>/dev/null || true
# sudo pip3 install -U click requests requests-toolbelt qrcode[pil] beautifulsoup4

import os, click

WORK_PATH = os.path.abspath(os.path.dirname(__file__))


@click.group()
def cli():
    """
    The CLI is a commands to RR.
    """
    pass


def mutually_exclusive_options(ctx, param, value):
    other_option = "file" if param.name == "data" else "data"
    if value is not None and ctx.params.get(other_option) is not None:
        raise click.UsageError(f"Illegal usage: `{param.name}` is mutually exclusive with `{other_option}`.")
    return value


def validate_required_param(ctx, param, value):
    if not value and "file" not in ctx.params and "data" not in ctx.params:
        raise click.UsageError(f"Missing required parameter: {param.name}")
    return value


def _resolve_and_set_hosts(domain):
    """
    Resolve domain via DoH and set /etc/hosts entry. Returns True if successful.
    """
    import json, requests, urllib3, subprocess
    from requests.adapters import HTTPAdapter
    from requests.packages.urllib3.util.retry import Retry  # type: ignore

    adapter = HTTPAdapter(max_retries=Retry(total=1, backoff_factor=1, status_forcelist=[500, 502, 503, 504]))
    session = requests.Session()
    session.mount("http://", adapter)
    session.mount("https://", adapter)
    urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)

    doh_services = [
        ("https://cloudflare-dns.com/dns-query?name={}&type=A", {"accept": "application/dns-json"}),
        ("https://dns.google/resolve?name={}&type=A", {}),
        ("https://dns.alidns.com/resolve?name={}&type=A", {}),
    ]

    # Check if domain is already reachable via ping
    try:
        ret = subprocess.run(
            ["ping", "-c", "1", "-W", "1", domain],
            capture_output=True, text=True, timeout=5,
            # Passing a bare dict would replace the whole environment, so PATH is
            # lost and only os.defpath is searched for the ping binary.
            env={**os.environ, "LC_ALL": "C"}
        )
        if ret.returncode == 0:
            return True  # Already reachable
    except Exception:
        pass

    for url_tpl, headers in doh_services:
        try:
            req = session.get(url_tpl.format(domain), headers=headers, timeout=5, verify=False)
            req.encoding = "utf-8"
            data = json.loads(req.text)
            for ans in data.get("Answer", []):
                if ans.get("type") == 1:
                    ip = ans["data"]
                    # Drop stale entries for this domain, otherwise they keep
                    # shadowing the one appended below. The name is compared field by
                    # field rather than through a regex so that a dot cannot act as a
                    # wildcard and take unrelated hosts with it. Comments are kept.
                    try:
                        with open("/etc/hosts", "r") as f:
                            lines = f.readlines()
                        kept = [
                            l for l in lines
                            if l.lstrip().startswith("#") or domain not in l.split()[1:]
                        ]
                        # A last line without a newline would be merged with ours.
                        if kept and not kept[-1].endswith("\n"):
                            kept[-1] += "\n"
                        if kept != lines:
                            with open("/etc/hosts", "w") as f:
                                f.writelines(kept)
                    except OSError:
                        pass
                    with open("/etc/hosts", "a") as f:
                        f.write(f"{ip:<16s}{domain}\n")
                    return True
        except Exception:
            continue
    return False


def _find_offline_data_file(filename):
    candidates = []
    override_dir = os.environ.get("RR_OFFLINE_DATA_DIR", "").strip()
    if override_dir:
        candidates.append(os.path.join(override_dir, filename))
    candidates.append(os.path.join(WORK_PATH, "..", "data", filename))
    candidates.append(os.path.join(WORK_PATH, "..", "..", "..", "..", "..", "docs", filename))
    for path in candidates:
        if os.path.isfile(path):
            return path
    return None


def _load_offline_models(platforms_list=None):
    import json
    path = _find_offline_data_file("models.json")
    if not path:
        return []
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        return []
    if not isinstance(data, dict):
        return []
    wanted = {p.lower() for p in (platforms_list or []) if p}
    models = []
    seen = set()
    for arch, entry in data.items():
        if wanted and arch.lower() not in wanted:
            continue
        if not isinstance(entry, dict):
            continue
        for name in entry.get("models", []):
            if isinstance(name, str) and name and name not in seen:
                seen.add(name)
                models.append({"name": name, "arch": arch})
    models.sort(key=lambda k: (k["arch"], k["name"]))
    return models


def _load_offline_pats(model, version):
    import json
    path = _find_offline_data_file("pats.json")
    if not path:
        return {}
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        return {}
    if not isinstance(data, dict):
        return {}
    model_entries = data.get(model)
    if not isinstance(model_entries, dict):
        return {}
    valid = {}
    for k, v in model_entries.items():
        if isinstance(v, dict) and isinstance(v.get("url"), str) and v["url"]:
            valid[k] = {
                "url": v["url"].split("?")[0],
                "sum": v.get("sum", "0" * 32),
            }
    matched = {k: v for k, v in valid.items() if str(k).startswith(version)}
    selected = matched if matched else valid
    return {k: selected[k] for k in sorted(selected.keys(), reverse=True)}


def __fullversion(ver):
    arr = ver.split('-')
    a, b, c = (arr[0].split('.') + ['0', '0', '0'])[:3]
    d = arr[1] if len(arr) > 1 else '00000'
    e = arr[2] if len(arr) > 2 else '0'
    return f'{a}.{b}.{c}-{d}-{e}'


def _walk_payload(node):
    if isinstance(node, dict):
        yield node
        for value in node.values():
            yield from _walk_payload(value)
    elif isinstance(node, list):
        for item in node:
            yield from _walk_payload(item)


def _get_info_entries(data):
    if not isinstance(data, dict):
        return []
    info = data.get("info", {})
    if isinstance(info, dict):
        return [info]
    if isinstance(info, list):
        return [item for item in info if isinstance(item, dict)]
    return []


def _get_info_list(data, key):
    values = []
    for item in _get_info_entries(data):
        value = item.get(key, [])
        if isinstance(value, list):
            values.extend(value)
    return values


def _get_system_item(data):
    for info in _get_info_entries(data):
        for item in _walk_payload(info):
            files = item.get("files")
            if not isinstance(files, list) or not files:
                continue
            if not isinstance(files[0], dict) or "url" not in files[0]:
                continue
            if all(key in item for key in ("build_ver", "build_num", "nano")):
                return item
    return None


def _pat_version_key(item):
    dname = str(item.get("dname", ""))
    build_ver = item.get("build_ver", "")
    build_num = item.get("build_num", "")
    buildnano = item.get("nano", 0)
    required_ver = item.get("required_ver", build_ver)
    if "enterprise" in dname.lower():
        return __fullversion(f"{required_ver}-{build_num}-{buildnano}")
    return __fullversion(f"{build_ver}-{build_num}-{buildnano}")


def _extract_pats_from_payload(data, version, fetch_info=None, fetch_steps=None, check_url=None):
    pats = {}
    system_item = _get_system_item(data)
    if not system_item:
        return pats

    ver_parts = version.split('.')
    has_major = len(ver_parts) > 0 and bool(ver_parts[0])
    has_minor = len(ver_parts) > 1 and bool(ver_parts[1])

    build_num = system_item["build_num"]
    first_file = system_item["files"][0]
    V = _pat_version_key(system_item)
    if V not in pats:
        pats[V] = {
            'url': first_file['url'].split('?')[0],
            'sum': first_file.get('checksum', '0' * 32)
        }

    pub_vers = [
        I['build']
        for I in _get_info_list(data, 'pubVers')
        if isinstance(I, dict) and 'build' in I
    ]
    from_ver = min(pub_vers) if pub_vers else build_num

    for I in _get_info_list(data, 'productVers'):
        if not isinstance(I, dict) or 'version' not in I:
            continue
        if not str(I['version']).startswith(version):
            continue
        if (not has_major or not has_minor) and fetch_info is not None:
            parts_tmp = str(I['version']).split('.')
            major_tmp = f"&major={parts_tmp[0]}" if len(parts_tmp) > 0 and parts_tmp[0] else ""
            minor_tmp = f"&minor={parts_tmp[1]}" if len(parts_tmp) > 1 and parts_tmp[1] else ""
            data_tmp = fetch_info(major_tmp, minor_tmp)
            system_item_tmp = _get_system_item(data_tmp) if data_tmp else None
            if system_item_tmp:
                tmp_file = system_item_tmp['files'][0]
                V = _pat_version_key(system_item_tmp)
                if V not in pats:
                    pats[V] = {
                        'url': tmp_file['url'].split('?')[0],
                        'sum': tmp_file.get('checksum', '0' * 32)
                    }

        if fetch_steps is None:
            continue
        versions_list = I.get('versions', [])
        if not isinstance(versions_list, list):
            continue
        for J in versions_list:
            if not isinstance(J, dict) or 'build' not in J:
                continue
            data_steps = fetch_steps(from_ver, J['build'])
            if not isinstance(data_steps, dict):
                continue
            for S in data_steps.get('upgrade_steps', []):
                if not isinstance(S, dict):
                    continue
                if not S.get('full_patch') or not str(S.get('build_ver', '')).startswith(version):
                    continue
                step_files = S.get('files')
                if not isinstance(step_files, list) or not step_files or not isinstance(step_files[0], dict) or 'url' not in step_files[0]:
                    continue
                V = _pat_version_key(S)
                if V not in pats:
                    pat_url = step_files[0]['url'].split('?')[0]
                    if check_url is not None and not check_url(pat_url):
                        continue
                    pats[V] = {
                        'url': pat_url,
                        'sum': step_files[0].get('checksum', '0' * 32)
                    }

    return pats


@cli.command()
@click.option("-d", "--data", type=str, callback=mutually_exclusive_options, is_eager=True, help="The data of QRCode.")
@click.option("-f", "--file", type=str, callback=mutually_exclusive_options, is_eager=True, help="The file of QRCode.")
@click.option("--validate", is_flag=True, callback=validate_required_param, expose_value=False, is_eager=True)
@click.option("-l", "--location", type=click.IntRange(0, 7), required=True, help="The location of QRCode. (range 0<=x<=7)")
@click.option("-o", "--output", type=str, required=True, help="The output file of QRCode.")
def makeqr(data, file, location, output):
    """
    Generate a QRCode.
    """
    try:
        import fcntl, struct
        import qrcode
        from PIL import Image

        FBIOGET_VSCREENINFO = 0x4600
        FBIOPUT_VSCREENINFO = 0x4601
        FBIOGET_FSCREENINFO = 0x4602
        FBDEV = "/dev/fb0"

        if data:
            qr = qrcode.QRCode(version=1, box_size=10, error_correction=qrcode.constants.ERROR_CORRECT_H, border=4)
            qr.add_data(data)
            qr.make(fit=True)
            img = qr.make_image(fill_color="purple", back_color="white").convert("RGBA")
            pixels = img.load()
            for i in range(img.size[0]):
                for j in range(img.size[1]):
                    if pixels[i, j] == (255, 255, 255, 255):
                        pixels[i, j] = (255, 255, 255, 0)

            logo_path = os.path.join(WORK_PATH, "logo.png")
            if os.path.exists(logo_path):
                icon = Image.open(logo_path).convert("RGBA")
                img.paste(icon.resize((img.size[0] // 5, img.size[1] // 5)), ((img.size[0] - img.size[0] // 5) // 2, (img.size[1] - img.size[1] // 5) // 2))

        elif file:
            img = Image.open(file)
            # img = img.convert("RGBA")
            # pixels = img.load()
            # for i in range(img.size[0]):
            #     for j in range(img.size[1]):
            #         if pixels[i, j] == (255, 255, 255, 255):
            #             pixels[i, j] = (255, 255, 255, 0)
        else:
            raise click.UsageError("Either data or file must be provided.")

        with open(FBDEV, "rb") as fb:
            vi = fcntl.ioctl(fb, FBIOGET_VSCREENINFO, bytes(160))
            res = struct.unpack("I" * 40, vi)
            xres, yres = res[0], res[1] if res[0] and res[1] else (1920, 1080)

        img = img.resize((xres // 8, xres // 8))
        alpha = Image.new("RGBA", (xres, yres), (0, 0, 0, 0))
        loc = (img.size[0] * location, alpha.size[1] - img.size[1])
        alpha.paste(img, loc)
        alpha.save(output)

    except Exception as e:
        click.echo(f"Error: {e}")


@cli.command()
@click.option("-p", "--platforms", type=str, help="The platforms of Syno.")
def getmodels(platforms=None):
    """
    Get Syno Models.
    """
    import re, json, requests, urllib3
    from requests.adapters import HTTPAdapter
    from requests.packages.urllib3.util.retry import Retry  # type: ignore

    adapter = HTTPAdapter(max_retries=Retry(total=3, backoff_factor=1, status_forcelist=[500, 502, 503, 504]))
    session = requests.Session()
    session.mount("http://", adapter)
    session.mount("https://", adapter)
    urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)

    PS = platforms.lower().replace(",", " ").split() if platforms else []

    models = []
    try:
        _resolve_and_set_hosts("update7.synology.com")
        url = "https://update7.synology.com/autoupdate/genRSS.php?include_beta=1"

        req = session.get(url, timeout=10, verify=False)
        req.encoding = "utf-8"
        p = re.compile(r"<mUnique>(.*?)</mUnique>.*?<mLink>(.*?)</mLink>", re.MULTILINE | re.DOTALL)
        data = p.findall(req.text)
        for item in data:
            if not "DSM" in item[1]:
                continue
            arch = item[0].split("_")[1]
            if "enterprise" in item[1].split("/")[-1].lower():
                name = item[1].split("/")[-1].split("_")[2].replace("%2B", "+")
            else:
                name = item[1].split("/")[-1].split("_")[1].replace("%2B", "+")
            if PS and arch.lower() not in PS:
                continue
            if not any(m["name"] == name for m in models):
                models.append({"name": name, "arch": arch})

        models.sort(key=lambda k: (k["arch"], k["name"]))

    except Exception as e:
        click.echo(f"Error: {e}", err=True)

    if not models:
        models = _load_offline_models(PS)
        if models:
            click.echo("Using offline models.json fallback", err=True)

    print(json.dumps(models, indent=4))


@cli.command()
@click.option("-p", "--platforms", type=str, help="The platforms of Syno.")
def getmodelsbykb(platforms=None):
    """
    Get Syno Models.
    """
    import re, json, requests, urllib3
    from bs4 import BeautifulSoup
    from requests.adapters import HTTPAdapter
    from requests.packages.urllib3.util.retry import Retry  # type: ignore

    adapter = HTTPAdapter(max_retries=Retry(total=3, backoff_factor=1, status_forcelist=[500, 502, 503, 504]))
    session = requests.Session()
    session.mount("http://", adapter)
    session.mount("https://", adapter)
    urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)

    PS = platforms.lower().replace(",", " ").split() if platforms else []

    models = []
    try:
        _resolve_and_set_hosts("kb.synology.com")
        url = "https://kb.synology.com/en-us/DSM/tutorial/What_kind_of_CPU_does_my_NAS_have"
        #_resolve_and_set_hosts("kb.synology.cn")
        #url = "https://kb.synology.cn/zh-cn/DSM/tutorial/What_kind_of_CPU_does_my_NAS_have"

        req = session.get(url, timeout=10, verify=False)
        req.encoding = "utf-8"
        bs = BeautifulSoup(req.text, "html.parser")
        p = re.compile(r"data: (.*?),$", re.MULTILINE | re.DOTALL)
        data = json.loads(p.search(bs.find("script", string=p).prettify()).group(1))
        model = "(.*?)"  # (.*?): all, FS6400: one
        p = re.compile(r"<td>{}<\/td><td>(.*?)<\/td><td>(.*?)<\/td><td>(.*?)<\/td><td>(.*?)<\/td><td>(.*?)<\/td><td>(.*?)<\/td>".format(model), re.MULTILINE | re.DOTALL)
        it = p.finditer(data["preload"]["content"].replace("\n", "").replace("\t", ""))
        for i in it:
            d = i.groups()
            if len(d) == 6:
                d = model + d
            if PS and d[5].lower() not in PS:
                continue
            models.append({"name": d[0].split("<br")[0], "arch": d[5].lower()})
    except Exception as e:
        # click.echo(f"Error: {e}")
        pass

    models.sort(key=lambda x: (x["arch"], x["name"]))
    print(json.dumps(models, indent=4))


@cli.command()
@click.option("-m", "--model", type=str, required=True, help="The model of Syno.")
@click.option("-v", "--version", type=str, required=True, help="The version of Syno.")
def getpats4mv(model, version):
    import json, requests, urllib3
    from requests.adapters import HTTPAdapter
    from requests.packages.urllib3.util.retry import Retry  # type: ignore

    adapter = HTTPAdapter(max_retries=Retry(total=3, backoff_factor=1, status_forcelist=[500, 502, 503, 504]))
    session = requests.Session()
    session.mount("http://", adapter)
    session.mount("https://", adapter)
    urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)

    endpoints = [
        ("www.synology.com", "https://www.synology.com/api/support/findDownloadInfo?lang=zh-tw", "https://www.synology.com/api/support/findUpgradeSteps?"),
        ("www.synology.cn", "https://www.synology.cn/api/support/findDownloadInfo?lang=zh-cn", "https://www.synology.cn/api/support/findUpgradeSteps?"),
    ]
    ver_parts = version.split('.')
    major = f"&major={ver_parts[0]}" if len(ver_parts) > 0 and ver_parts[0] else ""
    minor = f"&minor={ver_parts[1]}" if len(ver_parts) > 1 and ver_parts[1] else ""
    product = model.replace('+', '%2B')

    pats = {}
    for host, urlInfo, urlSteps in endpoints:
        try:
            _resolve_and_set_hosts(host)
            req = session.get(f"{urlInfo}&product={product}{major}{minor}", timeout=10, verify=False)
            req.raise_for_status()
            req.encoding = "utf-8"
            data = json.loads(req.text)

            def _fetch_info(major_tmp, minor_tmp, _url_info=urlInfo):
                try:
                    req_tmp = session.get(f"{_url_info}&product={product}{major_tmp}{minor_tmp}", timeout=10, verify=False)
                    if req_tmp.status_code != 200:
                        return None
                    req_tmp.encoding = "utf-8"
                    return json.loads(req_tmp.text)
                except Exception as err:
                    click.echo(f"Error: {err}", err=True)
                    return None

            def _fetch_steps(from_ver, to_ver, _url_steps=urlSteps):
                try:
                    req_steps = session.get(f"{_url_steps}&product={product}&from_ver={from_ver}&to_ver={to_ver}", timeout=10, verify=False)
                    if req_steps.status_code != 200:
                        return None
                    req_steps.encoding = "utf-8"
                    return json.loads(req_steps.text)
                except Exception as err:
                    click.echo(f"Error: {err}", err=True)
                    return None

            def _check_url(pat_url):
                try:
                    req_pat = session.head(pat_url, timeout=10, verify=False)
                    return req_pat.status_code != 403
                except Exception:
                    return True

            pats = _extract_pats_from_payload(data, version, _fetch_info, _fetch_steps, _check_url)
            if pats:
                break
            click.echo(f"Error: Failed to find system release info for {model} {version} on {host}", err=True)
        except Exception as e:
            click.echo(f"Error: {host}: {e}", err=True)
            continue

    if not pats:
        pats = _load_offline_pats(model, version)
        if pats:
            click.echo("Using offline pats.json fallback", err=True)

    pats = {k: pats[k] for k in sorted(pats.keys(), reverse=True)}
    print(json.dumps(pats, indent=4))


if __name__ == "__main__":
    cli()
