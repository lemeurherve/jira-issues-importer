#!/usr/bin/env python3
"""
Checks the imports recorded in logs/possible-duplicate-imports.tsv (see Importer.POSSIBLE_DUPLICATES_LOG)
for issues that GitHub created more than once, and prints any duplicates found.

- resubmitted-after-pending: an import GitHub left pending was submitted again. Each submission that was
  not used is looked up: if GitHub imported it after all, that issue is a duplicate of the one used.
- post-retried-after-http-5xx: the import POST got a server error and was sent again, so GitHub may have
  accepted both. The repository is searched for issues with the same title.

Usage: ./check_import_duplicates.py [<log file>]
Uses JIRA_MIGRATION_GITHUB_ACCESS_TOKEN, or the token of the gh CLI if it is not set.
Exits with 1 if a duplicate (or possible duplicate) was found.
"""
import csv
import os
import subprocess
import sys
import time

import requests

DEFAULT_LOG = os.path.join('logs', 'possible-duplicate-imports.tsv')


def github_token():
    token = os.getenv('JIRA_MIGRATION_GITHUB_ACCESS_TOKEN')
    if token:
        return token
    return subprocess.run(['gh', 'auth', 'token'], check=True, capture_output=True, text=True).stdout.strip()


def get(session, url, **kwargs):
    for attempt in range(5):
        response = session.get(url, timeout=(15, 60), **kwargs)
        if response.status_code in (403, 429, 500, 502, 503, 504):
            time.sleep(int(response.headers.get('retry-after', 0)) or 10 * 2 ** attempt)
            continue
        return response
    return response


def html_url(api_url):
    return api_url.replace('api.github.com/repos/', 'github.com/')


def main():
    log_path = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_LOG
    if not os.path.exists(log_path):
        print(f'No {log_path}: nothing was resubmitted or retried')
        return 0
    with open(log_path, encoding='utf-8') as f:
        rows = list(csv.DictReader(f, delimiter='\t', quoting=csv.QUOTE_NONE))

    session = requests.Session()
    session.headers.update({
        'Accept': 'application/vnd.github.golden-comet-preview+json',
        'Authorization': f'token {github_token()}',
    })

    problems = 0
    checked_status_urls = set()
    checked_titles = set()
    for row in rows:
        key, repo, reason = row['jira_key'], row['repo'], row['reason']
        if reason == 'resubmitted-after-pending':
            if row['outcome'] == 'used' or row['status_url'] in checked_status_urls:
                continue
            checked_status_urls.add(row['status_url'])
            used = [r['status_url'] for r in rows
                    if r['jira_key'] == key and r['repo'] == repo and r['outcome'] == 'used']
            response = get(session, row['status_url'])
            if response.status_code != 200:
                print(f'? {repo} {key}: could not check {row["status_url"]} (HTTP {response.status_code})')
                problems += 1
                continue
            data = response.json()
            if data.get('status') == 'imported':
                used_issue = ''
                if used:
                    used_response = get(session, used[-1])
                    if used_response.status_code == 200:
                        used_issue = used_response.json().get('issue_url', '')
                print(f'DUPLICATE {repo} {key}: {html_url(data["issue_url"])} '
                      f'(the import used {html_url(used_issue) if used_issue else "no submission: run failed"})')
                problems += 1
            elif data.get('status') == 'pending':
                print(f'? {repo} {key}: {row["status_url"]} is still pending, check again later')
                problems += 1
            else:
                print(f'ok {repo} {key}: unused submission {data.get("status")}')
        elif reason.startswith('post-retried-after-http-'):
            if (repo, key) in checked_titles:
                continue
            checked_titles.add((repo, key))
            title = row['title'].replace('"', ' ')
            response = get(session, 'https://api.github.com/search/issues',
                           params={'q': f'repo:{repo} is:issue in:title "{title}"', 'per_page': 20})
            time.sleep(2.5)  # search API allows 30 requests a minute
            if response.status_code != 200:
                print(f'? {repo} {key}: search failed (HTTP {response.status_code}), check "{row["title"]}" by hand')
                problems += 1
                continue
            exact = [i for i in response.json()['items'] if ' '.join(i['title'].split()) == row['title']]
            if len(exact) > 1:
                print(f'POSSIBLE DUPLICATE {repo} {key}: {len(exact)} issues titled "{row["title"]}": '
                      + ', '.join(i['html_url'] for i in exact))
                problems += 1
            else:
                print(f'ok {repo} {key}: {len(exact)} issue titled "{row["title"]}"')

    print(f'\nChecked {len(rows)} logged rows, {problems} to look at')
    return 1 if problems else 0


if __name__ == '__main__':
    sys.exit(main())
