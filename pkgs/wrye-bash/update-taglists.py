#!/usr/bin/env nix-shell
#!nix-shell -i python3 -p "python3.withPackages(ps: with ps; [ httpx ])" gitMinimal
"""
Fetches and updates taglists based on https://github.com/Mic92/nix-update and nixpkgs update script.
"""

import asyncio
import base64
import hashlib
import json
import re
import xml.etree.ElementTree as ET
from pathlib import Path
from subprocess import check_output
from typing import Any, Final
from urllib.parse import urlparse

import httpx

ROOT: Final[str] = (
    check_output(
        [
            "git",
            "rev-parse",
            "--show-toplevel",
        ]
    )
    .decode("utf-8")
    .strip()
)

SHA40: Final = re.compile(r"[0-9a-f]{40}")

GAMES: Final[dict[str, str]] = {
    "Enderal": "enderal",
    "Fallout3": "fallout3",
    "FalloutNV": "falloutnv",
    "Fallout4": "fallout4",
    "Morrowind": "morrowind",
    "Oblivion": "oblivion",
    "Skyrim": "skyrim",
    "SkyrimSE": "skyrimse",
    "Starfield": "starfield",
}


async def check_subprocess_output(*args: str, **kwargs: Any) -> bytes:
    """
    Emulate check and capture_output arguments of subprocess.run function.
    """
    process = await asyncio.create_subprocess_exec(*args, **kwargs)
    # We need to use communicate() instead of wait(), as the OS pipe buffers
    # can fill up and cause a deadlock.
    stdout, stderr = await process.communicate()

    if process.returncode != 0:
        error = stderr.decode() if stderr else ""
        raise RuntimeError(f"{args} failed: {error}")

    return stdout


def sha256_sri(data: bytes) -> str:
    digest = hashlib.sha256(data).digest()
    return f"sha256-{base64.b64encode(digest).decode('ascii')}"


async def fetch_game_data(
    client: httpx.AsyncClient, game: str, repo: str
) -> tuple[str, dict[str, str]]:
    atom_response = await client.get(
        f"https://github.com/loot/{repo}/commits/v0.26.atom"
    )
    atom_response.raise_for_status()

    tree = ET.fromstring(atom_response.text)
    commits = tree.findall(".//{http://www.w3.org/2005/Atom}entry")
    if len(commits) == 0:
        msg = "Cannot parse ATOM feed: missing commit"
        raise RuntimeError(msg)

    commit = commits[0]
    link = commit.find("{http://www.w3.org/2005/Atom}link")
    if link is None:
        msg = "Cannot parse ATOM feed: missing link"
        raise RuntimeError(msg)

    url = urlparse(link.attrib["href"])
    rev = url.path.rsplit("/", maxsplit=1)[-1]
    if not SHA40.fullmatch(rev):
        raise RuntimeError(f"Unexpected commit SHA {rev!r} for loot/{repo}")

    taglist_url = f"https://raw.githubusercontent.com/loot/{repo}/{rev}/masterlist.yaml"
    taglist_response = await client.get(taglist_url)
    taglist_response.raise_for_status()

    return game, {
        "url": taglist_url,
        "hash": sha256_sri(taglist_response.content),
    }


async def main() -> None:
    async with httpx.AsyncClient(follow_redirects=True) as client:
        tasks = [fetch_game_data(client, game, repo) for game, repo in GAMES.items()]
        results = await asyncio.gather(*tasks)

    taglists = dict(sorted(results))

    Path(ROOT).joinpath("pkgs/wrye-bash/taglists.json").write_text(
        json.dumps(taglists, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )

    changed_files_output = await check_subprocess_output(
        "git",
        "diff",
        "--name-only",
        "HEAD",
        "--",
        "pkgs/wrye-bash/taglists.json",
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
        cwd=ROOT,
    )
    changed_files = changed_files_output.decode("utf-8").splitlines()
    if len(changed_files) == 0:
        return

    await check_subprocess_output(
        "git",
        "add",
        *changed_files,
        stderr=asyncio.subprocess.PIPE,
        cwd=ROOT,
    )
    await check_subprocess_output(
        "git",
        "commit",
        "--quiet",
        "-m",
        "wrye-bash: update taglists.json",
        stderr=asyncio.subprocess.PIPE,
        cwd=ROOT,
    )


if __name__ == "__main__":
    asyncio.run(main())
