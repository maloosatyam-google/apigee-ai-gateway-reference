#!/usr/bin/env python3
"""Render deployment placeholders in a proxy bundle or template directory.

Proxy bundles in this repo never contain project IDs, hostnames or resource IDs.
Instead they carry placeholders such as ``__GCP_PROJECT_ID__``. This script copies a
source tree to a destination and replaces every ``__NAME__`` with the value of the
environment variable ``NAME`` (see scripts/lib/config.sh and .env.example).

Modular policy toggles (applied only to the rendered output copy, never source):
  * ``DEPLOY_SEMANTIC_CACHE=false`` -> disables ``SCL-Semantic-Cache-Lookup.xml`` and
    ``SCP-Semantic-Cache-Populate.xml`` (``enabled="false"``) and supplies inert
    ``VECTOR_SEARCH_*`` values so ``ai-gateway-v1`` deploys cleanly without Vertex AI
    Vector Search.
  * ``DEPLOY_MODEL_ARMOR=false``    -> disables ``SUP-UserPrompt.xml`` and
    ``SMR-SanitizeModelResponse.xml`` (``enabled="false"``) so ``ai-gateway-v1`` deploys
    and runs without Model Armor templates.

    render_tokens.py <src_dir> <dst_dir>
    render_tokens.py --check <dir>      # list the placeholders a tree needs
"""
import os
import re
import shutil
import sys

TOKEN = re.compile(r"__([A-Z][A-Z0-9_]*[A-Z0-9])__")
TEXT_EXT = {".xml", ".js", ".json", ".yaml", ".yml", ".properties", ".tmpl", ".py", ".txt"}

VECTOR_DEFAULTS_WHEN_DISABLED = {
    "VECTOR_SEARCH_ENDPOINT_HOST": "0.0.0.0",
    "VECTOR_SEARCH_INDEX_ENDPOINT_ID": "disabled",
    "VECTOR_SEARCH_INDEX_ID": "disabled",
}


def _flag_enabled(name, default=True):
    raw = os.environ.get(name, "").strip().lower()
    if not raw:
        return default
    return raw not in ("0", "false", "no", "off", "skip")


def _is_text(path):
    return os.path.splitext(path)[1].lower() in TEXT_EXT


def tokens_in(root):
    found = {}
    for dirpath, _, files in os.walk(root):
        for f in files:
            p = os.path.join(dirpath, f)
            if not _is_text(p):
                continue
            with open(p, encoding="utf-8") as fh:
                for name in TOKEN.findall(fh.read()):
                    found.setdefault(name, set()).add(os.path.relpath(p, root))
    return found


def _disable_policy_xml(policy_path):
    if not os.path.isfile(policy_path):
        return
    with open(policy_path, encoding="utf-8") as fh:
        xml = fh.read()
    updated = re.sub(r'(\benabled\s*=\s*")true(")', r"\1false\2", xml, count=1)
    if updated != xml:
        with open(policy_path, "w", encoding="utf-8") as fh:
            fh.write(updated)


def render(src, dst):
    cache_enabled = _flag_enabled("DEPLOY_SEMANTIC_CACHE", default=True)
    armor_enabled = _flag_enabled("DEPLOY_MODEL_ARMOR", default=True)

    env_map = dict(os.environ)
    if not cache_enabled:
        for k, v in VECTOR_DEFAULTS_WHEN_DISABLED.items():
            if not env_map.get(k):
                env_map[k] = v

    needed = tokens_in(src)
    missing = sorted(n for n in needed if not env_map.get(n))
    if missing:
        for n in missing:
            print(f"render_tokens: no value for __{n}__ (used in {', '.join(sorted(needed[n]))})", file=sys.stderr)
        if all(n in VECTOR_DEFAULTS_WHEN_DISABLED for n in missing):
            print(
                "Set VECTOR_SEARCH_* in .env, run 'bootstrap vectorsearch', or set DEPLOY_SEMANTIC_CACHE=false to deploy without Semantic Cache.",
                file=sys.stderr,
            )
        else:
            print("Set these in .env (see .env.example).", file=sys.stderr)
        sys.exit(1)

    if os.path.exists(dst):
        shutil.rmtree(dst)
    shutil.copytree(src, dst, ignore=shutil.ignore_patterns(".DS_Store"))

    for dirpath, _, files in os.walk(dst):
        for f in files:
            p = os.path.join(dirpath, f)
            if not _is_text(p):
                continue
            with open(p, encoding="utf-8") as fh:
                text = fh.read()
            new = TOKEN.sub(lambda m: env_map[m.group(1)], text)
            if new != text:
                with open(p, "w", encoding="utf-8") as fh:
                    fh.write(new)

    policies_dir = os.path.join(dst, "apiproxy", "policies")
    if not cache_enabled:
        for pol in ("SCL-Semantic-Cache-Lookup.xml", "SCP-Semantic-Cache-Populate.xml"):
            _disable_policy_xml(os.path.join(policies_dir, pol))
    if not armor_enabled:
        for pol in ("SUP-UserPrompt.xml", "SMR-SanitizeModelResponse.xml"):
            _disable_policy_xml(os.path.join(policies_dir, pol))


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--check":
        for name, files in sorted(tokens_in(sys.argv[2]).items()):
            print(f"{name}: {', '.join(sorted(files))}")
    elif len(sys.argv) == 3:
        render(sys.argv[1], sys.argv[2])
    else:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
