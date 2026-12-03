#!/usr/bin/env python3
"""解析 DI.FM 频道的真实播放地址，并生成一个可在浏览器播放的 HTML。

用法：
    python tool/difm_resolve_url.py                     # 默认 Trance，生成 difm_player.html
    python tool/difm_resolve_url.py --channel ambient   # 指定频道 key
    python tool/difm_resolve_url.py --channel-id 12     # 直接指定频道数字 id
    python tool/difm_resolve_url.py --open              # 解析完直接用默认浏览器打开

注意：签名地址绑定运行脚本这台机器的出口 IP，且约 24 小时过期。
脚本和浏览器必须在同一个网络；换网络 / 过期后重新运行即可。
"""

import argparse
import json
import re
import sys
import time
import urllib.parse
import urllib.request
import webbrowser
from pathlib import Path

UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/150.0.0.0 Safari/537.36"
)
BASE = "https://api.audioaddict.com/v1/di"
HTML_HEADERS = {
    "User-Agent": UA,
    "Accept": "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8",
    "Accept-Language": "en-US,en;q=0.9",
}
API_HEADERS = {
    "User-Agent": UA,
    "Accept": "application/json, text/plain, */*",
}


def fetch(url: str, headers: dict | None = None, timeout: int = 30):
    merged = dict(HTML_HEADERS)
    if headers:
        merged.update(headers)
    req = urllib.request.Request(url, headers=merged)
    with urllib.request.urlopen(req, timeout=timeout) as response:
        return response.status, response.read(), dict(response.headers)


def get_session():
    """从 di.fm 首页内嵌的 di.app.start({...}) 里取会话参数。"""
    for attempt in range(1, 6):
        try:
            _, body, _ = fetch("https://www.di.fm/")
            html = body.decode("utf-8", "ignore")
            session_key = re.search(r'"session_key":"([^"]+)"', html)
            audio_token = re.search(r'"audio_token":"([^"]+)"', html)
            if session_key and audio_token:
                print(f"[1/3] 会话获取成功（第 {attempt} 次）")
                return session_key.group(1), audio_token.group(1)
            print(f"[1/3] 首页返回验证页，重试 {attempt}/5 ...")
        except Exception as error:  # noqa: BLE001
            print(f"[1/3] 首页请求失败：{error}，重试 {attempt}/5 ...")
        time.sleep(attempt)
    raise RuntimeError("无法从 di.fm 首页获取会话信息，请稍后重试")


def resolve_channel_id(channel_key: str) -> int:
    _, body, _ = fetch(f"{BASE}/channels", API_HEADERS)
    channels = json.loads(body.decode("utf-8"))
    for channel in channels:
        if channel.get("key") == channel_key:
            return int(channel["id"])
    raise RuntimeError(f"找不到频道 key：{channel_key}")


def get_tracks(channel_id: int, session_key: str, audio_token: str):
    url = (
        f"{BASE}/routines/channel/{channel_id}"
        f"?tune_in=true&audio_token={urllib.parse.quote(audio_token)}"
        f"&_={int(time.time() * 1000)}"
    )
    _, body, _ = fetch(
        url,
        {**API_HEADERS, "X-Session-Key": session_key},
    )
    data = json.loads(body.decode("utf-8"))
    tracks = []
    for track in data.get("tracks", []):
        assets = (track.get("content") or {}).get("assets") or []
        if not assets:
            continue
        url = assets[0].get("url", "")
        if url.startswith("//"):
            url = "https:" + url
        if not url.startswith(("http://", "https://")):
            continue
        tracks.append(
            {
                "artist": track.get("display_artist", ""),
                "title": track.get("display_title", ""),
                "url": url,
            }
        )
    return data.get("routine_id"), tracks


def write_player(tracks, output: Path, channel_name: str):
    first = tracks[0]["url"]
    escaped = json.dumps(first)
    html = f"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<title>DI.FM - {channel_name}</title>
<style>
  body {{ background:#121212; color:#eee; font-family:system-ui,sans-serif;
         display:flex; flex-direction:column; align-items:center; justify-content:center;
         min-height:100vh; margin:0; gap:16px; }}
  audio {{ width:min(680px, 90vw); }}
  a {{ color:#8ab4f8; word-break:break-all; font-size:12px; }}
</style>
</head>
<body>
  <h2>DI.FM - {channel_name}</h2>
  <audio controls autoplay src={escaped}></audio>
  <p>签名地址（约 24 小时有效，绑定本机 IP）：</p>
  <a href={escaped}>{first}</a>
</body>
</html>
"""
    output.write_text(html, encoding="utf-8")
    print(f"[3/3] 播放器页面已生成：{output.resolve()}")


def main():
    parser = argparse.ArgumentParser(description="解析 DI.FM 真实播放地址")
    parser.add_argument("--channel", default="trance", help="频道 key，默认 trance")
    parser.add_argument("--channel-id", type=int, default=0, help="直接指定频道数字 id")
    parser.add_argument("--html", default="difm_player.html", help="生成的播放器 HTML 路径")
    parser.add_argument("--open", action="store_true", help="用默认浏览器打开播放器")
    args = parser.parse_args()

    session_key, audio_token = get_session()
    channel_id = args.channel_id or resolve_channel_id(args.channel)
    routine_id, tracks = get_tracks(channel_id, session_key, audio_token)
    print(f"[2/3] routine_id={routine_id}，共 {len(tracks)} 首曲目：")
    for index, track in enumerate(tracks, 1):
        print(f"  {index}. {track['artist']} - {track['title']}")
    if not tracks:
        raise RuntimeError("该频道没有返回可播放曲目")
    print(f"\n第一首播放地址：\n{tracks[0]['url']}\n")

    output = Path(args.html)
    write_player(tracks, output, args.channel)
    if args.open:
        webbrowser.open(output.resolve().as_uri())


if __name__ == "__main__":
    try:
        main()
    except Exception as error:  # noqa: BLE001
        print(f"失败：{error}", file=sys.stderr)
        sys.exit(1)
