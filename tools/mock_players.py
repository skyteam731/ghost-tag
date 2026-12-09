#!/usr/bin/env python3
"""Create and retire GhostTag test players on macOS using Python's stdlib."""

from __future__ import annotations

import argparse
import json
import os
import re
import secrets
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path
from typing import Any

DEFAULT_SERVER = "https://ghost.insetext.com"
STORE = Path(__file__).resolve().parent / ".mock-players" / "players.json"
ROOM_CODE = re.compile(r"^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{6}$")


class ScriptError(Exception):
    pass


def secure_store() -> dict[str, Any]:
    try:
        if STORE.exists():
            if STORE.is_symlink():
                raise ScriptError(f"拒绝读取符号链接凭证库：{STORE}")
            if STORE.stat().st_mode & 0o077:
                STORE.chmod(0o600)
            contents = json.loads(STORE.read_text(encoding="utf-8"))
            if not isinstance(contents, dict) or not isinstance(contents.get("players"), list):
                raise ScriptError(f"凭证库格式有误：{STORE}")
            return contents
    except OSError as error:
        raise ScriptError(f"无法读取本机凭证库：{error}") from error
    return {"players": []}


def write_store(contents: dict[str, Any]) -> None:
    STORE.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    STORE.parent.chmod(0o700)
    fd, temporary = tempfile.mkstemp(prefix=".players-", dir=STORE.parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            json.dump(contents, output, ensure_ascii=False, indent=2)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, STORE)
        STORE.chmod(0o600)
    finally:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass


def check_store_writable() -> None:
    try:
        STORE.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        STORE.parent.chmod(0o700)
        fd, temporary = tempfile.mkstemp(prefix=".write-check-", dir=STORE.parent)
        os.close(fd)
        os.unlink(temporary)
    except OSError as error:
        raise ScriptError(f"无法安全保存本机凭证，未向服务器加入玩家：{error}") from error


def api(server: str, room: str, path: str, *, token: str | None = None,
        body: dict[str, Any] | None = None) -> dict[str, Any]:
    request_headers = {"Accept": "application/json"}
    data = None
    if token:
        request_headers["Authorization"] = f"Bearer {token}"
    if body is not None:
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        request_headers["Content-Type"] = "application/json"
        request_headers["Idempotency-Key"] = str(uuid.uuid4())
    request = urllib.request.Request(
        f"{server}/api/v1/rooms/{room}{path}", data=data, headers=request_headers,
        method="POST" if body is not None else "GET",
    )
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            result = json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as error:
        try:
            details = json.loads(error.read().decode("utf-8"))
            message = details.get("error", {}).get("message", f"HTTP {error.code}")
        except (ValueError, AttributeError):
            message = f"HTTP {error.code}"
        raise ScriptError(message) from error
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as error:
        raise ScriptError(f"服务器连接失败：{error}") from error
    if not isinstance(result, dict):
        raise ScriptError("服务器返回的数据格式有误。")
    return result


def validate_room(code: str) -> str:
    normalized = code.strip().upper()
    if not ROOM_CODE.fullmatch(normalized):
        raise ScriptError("房间码应为 6 位大写字母或数字。")
    return normalized


def validate_server(server: str) -> str:
    parsed = urllib.parse.urlsplit(server.strip())
    if (parsed.scheme != "https" or not parsed.hostname or parsed.path not in ("", "/")
            or parsed.query or parsed.fragment or parsed.username or parsed.password):
        raise ScriptError("服务器地址须为 HTTPS 域名，例如 https://ghost.insetext.com。")
    return f"https://{parsed.netloc}"


def command_create(args: argparse.Namespace) -> None:
    server = validate_server(args.server)
    room = validate_room(args.room)
    check_store_writable()
    existing = secure_store()
    names = {item["nickname"] for item in existing["players"]
             if item["server"] == server and item["room"] == room}
    for index in range(args.count):
        nickname = args.nickname if args.nickname and index == 0 else f"模拟玩家-{secrets.token_hex(3)}"
        if len(nickname) > 24 or not nickname.strip():
            raise ScriptError("昵称需为 1 至 24 个字符。")
        nickname = nickname.strip()
        if nickname in names:
            raise ScriptError(f"模拟玩家昵称已登记：{nickname}。")
        result = api(server, room, "/join", body={"nickname": nickname})
        token = result.get("token")
        player_id = result.get("playerId")
        if not isinstance(token, str) or not isinstance(player_id, str):
            raise ScriptError("入房成功，但响应缺少玩家凭证。请联系主持人核对房间。")
        existing["players"].append({"server": server, "room": room, "nickname": nickname,
                                     "playerId": player_id, "token": token})
        names.add(nickname)
        write_store(existing)
        print(f"已加入 {room}：{nickname}（ID {player_id}）")
    print(f"模拟玩家凭证保存在本机权限受限的文件中：{STORE}")
    print("删除模拟玩家会让他们退出房间；服务器保留的历史积分和比赛记录不会被物理删除。")


def command_list(_: argparse.Namespace) -> None:
    entries = secure_store()["players"]
    if not entries:
        print("本机凭证库中没有模拟玩家。")
        return
    for index, player in enumerate(entries, 1):
        print(f"{index}. {player['nickname']} · 房间 {player['room']} · {player['server']}")


def command_delete(args: argparse.Namespace) -> None:
    check_store_writable()
    contents = secure_store()
    selected = [player for player in contents["players"]
                if (not args.room or player["room"] == args.room.upper())
                and (not args.nickname or player["nickname"] == args.nickname)]
    if not selected:
        raise ScriptError("凭证库中没有匹配的模拟玩家。")
    print("将让以下模拟玩家退出，并从此 Mac 的凭证库删除其令牌：")
    for player in selected:
        print(f"- {player['nickname']} · {player['room']} · {player['server']}")
    if not args.yes:
        if not sys.stdin.isatty() or input("继续？输入 yes 确认：").strip().lower() != "yes":
            raise ScriptError("已取消。")
    remaining = []
    failures = []
    for player in contents["players"]:
        if player not in selected:
            remaining.append(player)
            continue
        try:
            api(player["server"], player["room"], "/leave", token=player["token"], body={})
            print(f"已退出：{player['nickname']}（{player['room']}）")
        except ScriptError as error:
            failures.append((player, str(error)))
            remaining.append(player)
            print(f"未能退出 {player['nickname']}，令牌仍保留以便重试：{error}", file=sys.stderr)
    contents["players"] = remaining
    if remaining:
        write_store(contents)
    elif STORE.exists():
        STORE.unlink()
    if failures:
        raise ScriptError(f"{len(failures)} 名玩家未能退出，失败项仍保留在凭证库中。")
    print("完成。玩家已离开房间，本机令牌已删除。")


def command_interactive(_: argparse.Namespace) -> None:
    print("GhostTag 模拟玩家管理")
    print("服务器：" + DEFAULT_SERVER)
    while True:
        print("\n1. 加入模拟玩家\n2. 查看已登记玩家\n3. 退出模拟玩家\n0. 关闭")
        choice = input("请选择：").strip()
        try:
            if choice == "0":
                return
            if choice == "1":
                room = input("房间码：").strip()
                nickname = input("昵称（直接回车自动生成）：").strip() or None
                command_create(argparse.Namespace(server=DEFAULT_SERVER, room=room,
                                                   nickname=nickname, count=1))
            elif choice == "2":
                command_list(argparse.Namespace())
            elif choice == "3":
                room = input("房间码（直接回车处理全部）：").strip() or None
                nickname = input("昵称（直接回车按房间处理）：").strip() or None
                if not room and not nickname:
                    print("至少输入房间码或昵称。")
                    continue
                command_delete(argparse.Namespace(room=room, nickname=nickname, yes=False))
            else:
                print("请输入 0、1、2 或 3。")
        except (ScriptError, EOFError, KeyboardInterrupt) as error:
            if isinstance(error, ScriptError):
                print(f"错误：{error}")
            else:
                print("已关闭。")
                return


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="在 macOS 上创建、列出和移除鬼抓人模拟玩家。")
    commands = parser.add_subparsers(dest="command", required=True)
    create = commands.add_parser("create", help="向等待中的房间加入模拟玩家")
    create.add_argument("--server", default=DEFAULT_SERVER, help=f"HTTPS 服务端，默认 {DEFAULT_SERVER}")
    create.add_argument("--room", required=True, help="6 位房间码")
    create.add_argument("--nickname", help="首位玩家昵称，最多 24 字")
    create.add_argument("--count", type=int, default=1, help="加入人数 1–20，默认 1")
    create.set_defaults(run=command_create)
    listing = commands.add_parser("list", help="列出本机脚本登记的模拟玩家")
    listing.set_defaults(run=command_list)
    delete = commands.add_parser("delete", help="让脚本登记的模拟玩家退出房间")
    delete.add_argument("--room", help="只处理指定房间")
    delete.add_argument("--nickname", help="只处理此昵称")
    delete.add_argument("--yes", action="store_true", help="跳过交互确认")
    delete.set_defaults(run=command_delete)
    interactive = commands.add_parser("interactive", help="打开可双击运行的管理菜单")
    interactive.set_defaults(run=command_interactive)
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    if args.command == "create" and not 1 <= args.count <= 20:
        parser.error("--count 需在 1 至 20 之间。")
    if args.command == "delete" and not (args.room or args.nickname):
        parser.error("delete 需要 --room 或 --nickname 来限制删除范围。")
    try:
        args.run(args)
        return 0
    except ScriptError as error:
        print(f"错误：{error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
