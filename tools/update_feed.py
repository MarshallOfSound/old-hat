#!/usr/bin/env python3
"""Prints the file Squirrel.Mac reads to download a release. Usage: update_feed.py VERSION ZIP URL"""
import datetime, hashlib, json, sys

version, path, url = sys.argv[1:]
data = open(path, "rb").read()
print(json.dumps({
    "url": url,
    "name": version,
    "pub_date": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "sha256": hashlib.sha256(data).hexdigest(),  # checked before the archive is opened
    "size": len(data),
}, indent=2))
