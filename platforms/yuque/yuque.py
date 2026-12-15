#!/usr/bin/env python3
"""Read Yuque users, books, documents, and search results through Yuque API v2."""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from typing import Any


DEFAULT_API_URL = "https://www.yuque.com/api/v2"
DEFAULT_CREDENTIALS_FILE = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    ".private",
    "yuque",
    "credentials.json",
)


class YuqueAPIError(Exception):
    """An error returned by the Yuque API or the network layer."""


def api_request(path: str, params: dict[str, str] | None = None) -> Any:
    token = os.environ.get("YUQUE_PERSONAL_TOKEN")
    if not token:
        credentials_file = os.environ.get(
            "YUQUE_CREDENTIALS_FILE", DEFAULT_CREDENTIALS_FILE
        )
        profile = os.environ.get("YUQUE_PROFILE", "token-1")
        try:
            with open(credentials_file, encoding="utf-8") as credential:
                credentials = json.load(credential)
            token = credentials.get(profile)
        except FileNotFoundError:
            pass
        except (OSError, json.JSONDecodeError) as error:
            raise YuqueAPIError(
                f"Could not read Yuque credentials file {credentials_file}: {error}"
            ) from error

    if not token:
        token_file = os.environ.get("YUQUE_TOKEN_FILE")
        if token_file:
            token_file = os.path.expanduser(token_file)
            try:
                with open(token_file, encoding="utf-8") as credential:
                    token = credential.read().strip()
            except FileNotFoundError:
                pass
            except OSError as error:
                raise YuqueAPIError(
                    f"Could not read Yuque token file {token_file}: {error}"
                ) from error

    if not token:
        raise YuqueAPIError(
            "Set YUQUE_PERSONAL_TOKEN or save a profile with "
            "platforms/yuque/set-token.sh. Create a token at "
            "https://www.yuque.com/settings/tokens."
        )

    base_url = os.environ.get("YUQUE_BASE_URL", DEFAULT_API_URL).rstrip("/")
    url = f"{base_url}/{path.lstrip('/')}"
    if params:
        url = f"{url}?{urllib.parse.urlencode(params)}"

    request = urllib.request.Request(
        url,
        headers={
            "Accept": "application/json",
            "X-Auth-Token": token,
            "User-Agent": "yuque-read-cli/1.0",
        },
    )

    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            payload = json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as error:
        message = error.reason
        try:
            details = json.loads(error.read().decode("utf-8"))
            if isinstance(details, dict):
                message = details.get("message") or details.get("error") or message
        except (json.JSONDecodeError, UnicodeDecodeError):
            pass
        raise YuqueAPIError(f"Yuque API returned HTTP {error.code}: {message}") from error
    except (urllib.error.URLError, TimeoutError) as error:
        raise YuqueAPIError(f"Could not reach Yuque: {error}") from error
    except json.JSONDecodeError as error:
        raise YuqueAPIError("Yuque returned a response that is not valid JSON.") from error

    if isinstance(payload, dict) and "data" in payload:
        return payload["data"]
    return payload


def path_segment(value: str) -> str:
    return urllib.parse.quote(value, safe="/")


def print_json(value: Any) -> None:
    print(json.dumps(value, ensure_ascii=False, indent=2))


def command_me(_args: argparse.Namespace) -> None:
    print_json(api_request("/user"))


def command_search(args: argparse.Namespace) -> None:
    print_json(api_request("/search", {"q": args.query, "type": args.type}))


def command_books(args: argparse.Namespace) -> None:
    login = args.login
    if not login:
        user = api_request("/user")
        login = user.get("login") if isinstance(user, dict) else None
        if not login:
            raise YuqueAPIError("Could not determine the account login. Pass it as: books LOGIN")
    print_json(api_request(f"/users/{path_segment(login)}/repos"))


def command_book(args: argparse.Namespace) -> None:
    print_json(api_request(f"/repos/{path_segment(args.repo)}"))


def command_docs(args: argparse.Namespace) -> None:
    print_json(api_request(f"/repos/{path_segment(args.repo)}/docs"))


def command_doc(args: argparse.Namespace) -> None:
    repo = path_segment(args.repo)
    document = path_segment(args.doc)
    result = api_request(f"/repos/{repo}/docs/{document}")

    if args.format == "markdown" and isinstance(result, dict) and result.get("id"):
        try:
            markdown = api_request("/yfm/docs", {"doc_id": str(result["id"])})
            if isinstance(markdown, dict) and markdown.get("yfm") is not None:
                result["body"] = markdown["yfm"]
                result["format"] = "markdown"

                if markdown.get("title"):
                    result["title"] = markdown["title"]
        except YuqueAPIError:
            pass

    print_json(result)


def make_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Read Yuque accounts, knowledge bases, and documents using the Yuque API."
    )
    commands = parser.add_subparsers(dest="command", required=True)

    me = commands.add_parser("me", help="show the authenticated Yuque user")
    me.set_defaults(handler=command_me)

    search = commands.add_parser("search", help="search documents or knowledge bases")
    search.add_argument("query", help="text to search for")
    search.add_argument("--type", choices=("doc", "repo"), default="doc")
    search.set_defaults(handler=command_search)

    books = commands.add_parser("books", help="list knowledge bases for the current user")
    books.add_argument("login", nargs="?", help="Yuque account login, detected from the token by default")
    books.set_defaults(handler=command_books)

    book = commands.add_parser("book", help="get a knowledge base by ID or namespace")
    book.add_argument("repo", help="knowledge base ID or namespace, such as user/book")
    book.set_defaults(handler=command_book)

    docs = commands.add_parser("docs", help="list documents in a knowledge base")
    docs.add_argument("repo", help="knowledge base ID or namespace, such as user/book")
    docs.set_defaults(handler=command_docs)

    doc = commands.add_parser("doc", help="read a document by ID or slug")
    doc.add_argument("repo", help="knowledge base ID or namespace, such as user/book")
    doc.add_argument("doc", help="document ID or slug")
    doc.add_argument("--format", choices=("markdown", "lake", "html"), default="markdown")
    doc.set_defaults(handler=command_doc)

    return parser


def main() -> int:
    args = make_parser().parse_args()
    try:
        args.handler(args)
    except YuqueAPIError as error:
        print(f"Error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
