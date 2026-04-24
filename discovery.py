#!/usr/bin/env python3
"""
GitLab Discovery — Lists every group and project (repository) visible to
a GitLab personal access token and exports the results to CSV and JSON.

Features:
  - Automatic keyset pagination (handles thousands of projects)
  - Retry with exponential back-off on rate-limit (429) and server errors (5xx)
  - Scoped queries: all memberships, all visible, or a specific group tree
  - No third-party packages required — uses only the Python standard library

Prerequisites:
  - Python 3.8+
  - A GitLab Personal Access Token with the "read_api" scope
    (create at: GitLab -> Settings -> Access Tokens)
  - Network access to the target GitLab instance

How to run:
  Step 1: Set your GitLab token:
      export GITLAB_TOKEN=glpat-your-token-here          # Linux/macOS
      $env:GITLAB_TOKEN = "glpat-your-token-here"        # PowerShell
      set GITLAB_TOKEN=glpat-your-token-here              # Windows cmd

  Step 2: Run the script:
      python discovery.py --group "your-group-name"

  Step 3: Check the output files in the current directory:
      - gitlab_inventory.csv  (spreadsheet-ready table of all repos)
      - gitlab_inventory.json (full API payload for audit/reference)

Usage examples:
    python discovery.py --group my-org                    # one group + subgroups
    python discovery.py --token glpat-xxx --group my-org  # pass token directly
    python discovery.py --all-visible                     # everything visible
    python discovery.py --url https://gitlab.mycompany.com --group my-org

Troubleshooting:
  - "401 Unauthorized"  -> Token is expired or invalid.
  - "403 Forbidden"     -> Token needs the read_api scope.
  - Script hangs / slow -> Use --group to limit the scan scope.
"""

import argparse
import csv
import json
import os
import sys
import time
import urllib.parse
import urllib.request
from urllib.error import HTTPError, URLError


def die(msg: str, code: int = 1) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(code)


def api_get(url: str, token: str, retries: int = 3):
    """GET a GitLab API URL. Returns (parsed_json, response_headers).
    Handles 429 rate limits and transient 5xx errors with backoff."""
    req = urllib.request.Request(url, headers={
        "PRIVATE-TOKEN": token,
        "Accept": "application/json",
        "User-Agent": "gitlab-inventory-script/1.0",
    })
    for attempt in range(retries):
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                data = json.loads(resp.read().decode("utf-8"))
                return data, dict(resp.headers)
        except HTTPError as e:
            if e.code == 401:
                die("401 Unauthorized — check GITLAB_TOKEN (needs read_api scope).")
            if e.code == 403:
                die("403 Forbidden — token is invalid or lacks permission (needs read_api scope).")
            if e.code == 429 or 500 <= e.code < 600:
                wait = int(e.headers.get("Retry-After", 2 ** attempt))
                print(f"  HTTP {e.code}, retrying in {wait}s...", file=sys.stderr)
                time.sleep(wait)
                continue
            die(f"HTTP {e.code} on {url}: {e.read().decode('utf-8', 'ignore')[:200]}")
        except URLError as e:
            if attempt == retries - 1:
                die(f"Network error on {url}: {e.reason}")
            time.sleep(2 ** attempt)
    die(f"Giving up after {retries} retries on {url}")


def parse_next_link(link_header: str) -> str | None:
    """Extract the 'next' URL from an RFC 5988 Link header."""
    if not link_header:
        return None
    for part in link_header.split(","):
        segments = part.split(";")
        if len(segments) < 2:
            continue
        url = segments[0].strip().lstrip("<").rstrip(">")
        rel = segments[1].strip()
        if rel == 'rel="next"':
            return url
    return None


def paginate(base_url: str, token: str, params: dict):
    """Yield items across all pages using keyset pagination where possible."""
    params = dict(params)
    params.setdefault("per_page", "100")
    params.setdefault("pagination", "keyset")
    params.setdefault("order_by", "id")
    params.setdefault("sort", "asc")
    url = f"{base_url}?{urllib.parse.urlencode(params)}"
    while url:
        items, headers = api_get(url, token)
        for item in items:
            yield item
        url = parse_next_link(headers.get("Link", "") or headers.get("link", ""))


def fetch_groups(api_base: str, token: str, root_group: str | None):
    if root_group:
        # /groups/:id returns the group itself; /groups/:id/descendant_groups returns subgroups
        encoded = urllib.parse.quote_plus(root_group)
        root, _ = api_get(f"{api_base}/groups/{encoded}", token)
        yield root
        yield from paginate(f"{api_base}/groups/{encoded}/descendant_groups", token, {})
    else:
        yield from paginate(f"{api_base}/groups", token, {"all_available": "true"})


def fetch_projects(api_base: str, token: str, all_visible: bool, root_group: str | None):
    if root_group:
        encoded = urllib.parse.quote_plus(root_group)
        yield from paginate(
            f"{api_base}/groups/{encoded}/projects",
            token,
            {"include_subgroups": "true", "archived": "false", "statistics": "true"},
        )
    else:
        params = {"statistics": "true"}
        if not all_visible:
            params["membership"] = "true"
        yield from paginate(f"{api_base}/projects", token, params)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--url", default="https://gitlab.com",
                    help="GitLab base URL (default: https://gitlab.com)")
    ap.add_argument("--token",
                    help="GitLab personal access token (read_api scope). "
                         "If omitted, reads GITLAB_TOKEN env variable.")
    ap.add_argument("--group",
                    help="Limit to this group path, e.g. 'my-org' or 'my-org/team-a' (recommended)")
    ap.add_argument("--all-visible", action="store_true",
                    help="List every project the token can see (default: only memberships). "
                         "WARNING: on gitlab.com this can be very slow — use --group instead.")
    ap.add_argument("--out-prefix", default="gitlab_inventory",
                    help="Output filename prefix (default: gitlab_inventory)")
    args = ap.parse_args()

    token = args.token or os.environ.get("GITLAB_TOKEN")
    if not token:
        die("No token provided. Pass --token or set the GITLAB_TOKEN environment variable "
            "(personal access token, read_api scope).")

    api_base = args.url.rstrip("/") + "/api/v4"
    print(f"Connecting to {api_base}...", file=sys.stderr)

    # Sanity check the token
    user, _ = api_get(f"{api_base}/user", token)
    print(f"Authenticated as: {user['username']} ({user.get('name', '')})", file=sys.stderr)

    # Collect groups
    print("Fetching groups...", file=sys.stderr)
    groups = list(fetch_groups(api_base, token, args.group))
    print(f"  {len(groups)} group(s) found", file=sys.stderr)

    # Collect projects (= repositories)
    print("Fetching projects (repositories)...", file=sys.stderr)
    projects = list(fetch_projects(api_base, token, args.all_visible, args.group))
    print(f"  {len(projects)} project(s) / repo(s) found", file=sys.stderr)

    # Enrich projects with statistics and LFS info
    # (group project listings with keyset pagination omit statistics,
    #  and lfs_enabled may not be present in list responses)
    needs_enrichment = [p for p in projects
                        if not p.get("statistics") or "lfs_enabled" not in p]
    if needs_enrichment:
        print(f"Fetching repo details for {len(needs_enrichment)} project(s)...", file=sys.stderr)
        for i, p in enumerate(needs_enrichment, 1):
            detail, _ = api_get(f"{api_base}/projects/{p['id']}?statistics=true", token)
            p["statistics"] = detail.get("statistics", {})
            p["lfs_enabled"] = detail.get("lfs_enabled", False)
            if i % 25 == 0:
                print(f"  {i}/{len(needs_enrichment)} done...", file=sys.stderr)
        print(f"  {len(needs_enrichment)} project(s) enriched", file=sys.stderr)

    # Write JSON (full payload, useful for audits)
    json_path = f"{args.out_prefix}.json"
    with open(json_path, "w", encoding="utf-8") as f:
        json.dump({"groups": groups, "projects": projects}, f, indent=2)
    print(f"Wrote {json_path}", file=sys.stderr)

    # Write flat CSV (project = repo in GitLab)
    csv_path = f"{args.out_prefix}.csv"
    with open(csv_path, "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow([
            "project_id", "project_name", "path_with_namespace", "group_path",
            "visibility", "default_branch", "archived", "empty_repo",
            "repo_size_bytes", "lfs_enabled", "lfs_objects_size_bytes",
            "storage_size_bytes", "last_activity_at", "created_at",
            "http_clone_url", "ssh_clone_url", "web_url",
        ])
        for p in projects:
            stats = p.get("statistics") or {}
            ns = p.get("namespace") or {}
            w.writerow([
                p.get("id"),
                p.get("name"),
                p.get("path_with_namespace"),
                ns.get("full_path"),
                p.get("visibility"),
                p.get("default_branch"),
                p.get("archived"),
                p.get("empty_repo"),
                stats.get("repository_size"),
                p.get("lfs_enabled"),
                stats.get("lfs_objects_size"),
                stats.get("storage_size"),
                p.get("last_activity_at"),
                p.get("created_at"),
                p.get("http_url_to_repo"),
                p.get("ssh_url_to_repo"),
                p.get("web_url"),
            ])
    print(f"Wrote {csv_path}", file=sys.stderr)

    # Friendly grouped summary to stdout
    by_group: dict[str, list] = {}
    for p in projects:
        ns = (p.get("namespace") or {}).get("full_path", "(no namespace)")
        by_group.setdefault(ns, []).append(p)
    for group_path in sorted(by_group):
        print(f"\n[{group_path}]  ({len(by_group[group_path])} repo(s))")
        for p in sorted(by_group[group_path], key=lambda x: x.get("name", "")):
            print(f"  - {p.get('name')}  <{p.get('http_url_to_repo')}>")

    print(f"\nDiscovery complete. {len(projects)} repositories found across {len(groups)} groups.",
          file=sys.stderr)

if __name__ == "__main__":
    main()