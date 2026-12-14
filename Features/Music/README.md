# 音乐

在「设置 → 功能模块」打开「音乐」，从 Untitled 侧栏进入。新安装的音源、曲库、历史和收藏均为空。

1. 在「音源」点「添加音源」，选取洛雪 LX Music 2.0 的 `.js` 文件或输入 HTTPS 脚本链接。
2. 点「添加曲库」，导入洛雪配置导出的歌单备份 `.lxmc` 或 `.json`。也可以输入曲库 JSON 的 HTTPS 链接。
3. 到「搜索」输入关键词，用「歌曲」或「歌单」切换结果。歌曲可按标题和艺人查找，歌单可按名称查找。点开歌单可逐首播放或播放全部。
4. 歌曲开始播放后进入「历史」。星标可在「搜索」「历史」和「收藏」中切换。底部提供暂停、切歌和进度控制。

洛雪脚本的 `musicUrl` 接口接收已有歌曲的平台标识与元数据，并解析播放地址。搜索范围由你添加的曲库决定。[洛雪自定义音源说明](https://lxmusic.toside.cn/desktop/custom-source)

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

## 数据和资源

偏好保存在 `~/Library/Application Support/Untitled/Preferences/Music/`。旧版歌单中已有的歌曲首次读取时并入收藏，按歌曲标识去重。历史最多 100 首，收藏最多 200 首。每次搜索最多展示 100 首歌和 50 个歌单。最多添加 16 个音源或曲库，单个脚本最多 512 KiB，曲库 JSON 原文和解压上限为 2 MiB。

用户主动添加脚本时，独立的 App Sandbox 子进程使用 JavaScriptCore 读取音源声明。播放解析时，宿主为脚本转发有限的公网 HTTPS 请求。静态 HTTP、HTTPS 和 SOCKS 代理由系统 URLSession 路由，PAC 暂待支持。脚本使用独立的请求上下文。移除音源、停用音乐或退出 Untitled 会取消相应任务并释放播放器。切换 Untitled 页面时可持续播放。

`MusicTests` 使用合成曲库与静音文件覆盖空配置、洛雪歌单备份、歌曲和歌单搜索、收藏和历史持久化、旧收藏迁移与切歌。不同第三方脚本的兼容性和整应用持续播放的资源占用需按实际音源验证。
