# 音乐

在「设置 → 功能模块」打开「音乐」，从 Untitled 侧栏进入。新安装的音源、曲库、历史和收藏均为空。

1. 在「音源」点「添加音源」，选取洛雪 LX Music 2.0 的 `.js` 文件或输入 HTTPS 脚本链接。可导入多个脚本，但同一时刻**单选启用 1 个**音源，并在顶部选择优先音质（`128k` / `320k` / `flac` / `flac24bit`，高音质不可用时自动降级）。
2. 可选点「添加曲库」，导入洛雪配置导出的歌单备份 `.lxmc` 或 `.json`，或输入曲库 JSON 的 HTTPS 链接。
3. 到「搜索」输入关键词，按「聚合 / 网易 / 酷我 / 酷狗 / QQ / 咪咕」搜索歌曲，或切换「歌单」搜索在线歌单并展开完整曲目。
4. 播放时由当前单选音源解析直链并先做轻量 `Range` 探测；原平台不可播时自动跨平台换源（`findMusic`）到当前音源支持的其他平台，连播失败时自动跳播下一首。底部支持顺序、列表循环、单曲循环与随机播放。

[洛雪自定义音源说明](https://lxmusic.toside.cn/desktop/custom-source)

## 曲库文件

洛雪歌单备份可包含单个歌单、全部歌单或完整配置。音乐模块读取文件中的歌单和歌曲，匹配洛雪脚本时使用备份提供的平台与歌曲标识。HTTPS 曲库在添加时下载并保存本地副本。

自定义曲库 JSON 可以提供 `songs`、`playlists`，或者两者。歌曲可带 HTTPS 播放地址，也可提供洛雪 `platform` 和 `musicInfo`。下面的地址是格式示例。

```json
{
  "songs": [
    {"id": "example", "title": "歌曲名称", "artist": "艺人名称", "duration": 120,
     "url": "https://example.org/audio/example.mp3"}
  ],
  "playlists": [
    {"name": "歌单名称", "songs": [
      {"id": "example-lx", "title": "歌曲名称", "artist": "艺人名称", "duration": 120,
       "platform": "wy", "musicInfo": {"songmid": "example-id", "name": "歌曲名称", "singer": "艺人名称"}}
    ]}
  ]
}
```

## 数据与性能预算

偏好保存在 `~/Library/Application Support/Untitled/Preferences/Music/`。历史最多 100 首，收藏最多 200 首；每次搜索最多展示 100 首歌和 50 个歌单；最多添加 32 个音源和曲库，单个脚本与曲库上限均为 2 MiB。播放直链缓存上限 64 条、有效期 10 分钟，切换音源或停用模块时立即清空。

播放时仅在首次解析按需启动**单个**隔离的 App Sandbox 子进程（`UntitledLXMusicSource`）常驻复用，避免每首歌重复冷启动与初始化；子进程空闲时阻塞在 `poll`（0% CPU），设 192 MiB 内存看门狗，空闲 5 分钟后自动退出；切换音源、移除音源、停用音乐或退出 Untitled 时立即终止子进程并取消在途请求与播放器。网络请求允许最多 5 跳公网重定向并保持私网地址拦截；静态 HTTP/HTTPS/SOCKS 代理由系统路由。

不同第三方脚本的兼容性和整应用持续播放的资源占用需按实际音源验证。
