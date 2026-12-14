# LyricsBar

在 macOS 菜单栏里实时显示 Apple Music（「音乐」App）正在播放的歌词。

- **逐行同步**：自动获取带时间轴的 LRC 歌词，跟随播放进度切换，切歌、暂停、拖动进度条都会立即跟上。
- **固定宽度**：歌词区宽度由你设定，不会随歌词长短忽宽忽窄。
- **按演唱进度滚动**：一句歌词放不下时，在固定宽度内滚动，滚动速度跟这一句的演唱时长对齐，让正在唱的部分始终可见。
- **刘海屏适配**：自动避开刘海；空间不足时，优先显示歌词，把它左侧的其他菜单栏图标挤掉，而不是让歌词消失。
- 原生 Swift / AppKit 实现，单个源文件，无第三方依赖，不需要 Xcode 工程。

## 系统要求

- macOS 13 Ventura 或更新版本（Apple Silicon 和 Intel 均可）
- Xcode 或 Xcode Command Line Tools（用于编译；可通过 `xcode-select --install` 安装）

## 编译与安装

```bash
git clone https://github.com/Taki-Miyamitsu/LyricsBar.git
cd LyricsBar
./build.sh
cp -R build/LyricsBar.app /Applications/
open /Applications/LyricsBar.app
```

`build.sh` 会编译出同时支持 Apple Silicon 和 Intel 的通用版 `build/LyricsBar.app`，并做本地临时签名（ad-hoc）。

首次在「音乐」里播放歌曲时，macOS 会询问「LyricsBar 想要控制音乐」，请点 **允许**。LyricsBar 只用这项权限读取当前歌曲信息和播放进度。

LyricsBar 没有 Dock 图标，只在菜单栏显示。「音乐」未播放时显示为一个 ♪ 图标。

## 使用

点击菜单栏上的 LyricsBar 打开菜单：

| 选项 | 说明 |
|---|---|
| 显示宽度（滑块） | 拖动调整歌词区宽度，松开鼠标后生效。滑块的上限就是当前位置能放下的最大宽度 |
| 输入精确宽度… | 直接输入宽度数值（pt） |
| 字号 | 12–17，默认 14 |
| 歌词居中 | 能完整显示的短句居中，长句仍会滚动 |
| 显示翻译（如有） | 网易云音乐提供翻译时，显示在原文后面 |
| 显示作词/作曲等信息 | 默认隐藏歌词开头的制作人员信息 |
| 歌词提前 / 延后 0.2 秒 | 歌词时间轴不准时手动校正，每首歌单独记住 |
| 重新搜索歌词 | 跳过缓存重新查找，用于歌词配错的情况 |
| 登录时启动 | 开机后自动运行（建议先把 app 放进「应用程序」文件夹） |

### 刘海屏说明

macOS 会把放不下、碰到刘海的菜单栏图标整个隐藏。LyricsBar 的处理方式：

- 实际宽度取「你设的宽度」和「当前能放下的最大宽度」中较小的那个，保证歌词不会消失。
- 宽度上限只受歌词**右侧**图标的限制；左侧的图标会被挤进刘海隐藏（这些 app 仍正常运行）。
- 按住 ⌘ 拖动菜单栏图标可以调整位置：把 LyricsBar 放得越靠右，能用的宽度越大。**不要**把它拖到所有图标的最左边，那样它只能用刘海旁剩下的那点空间。

## 工作原理

1. **读取播放状态**：每 0.5 秒通过 AppleScript 查询「音乐」的当前歌曲和播放位置，并监听「音乐」的播放状态通知；两次查询之间按本地时钟推算进度，所以显示是平滑的。歌曲还在加载（报告「播放中」但进度不动）时会暂停计时，避免歌词乱跳。
2. **查找歌词**，按顺序尝试：
   - [LRCLIB](https://lrclib.net)：按歌名、歌手、专辑和时长精确匹配，然后模糊搜索；
   - 网易云音乐：按歌名 + 歌手搜索，必须对上歌手、时长相差 3 秒内，并排除翻唱、伴奏、Live 等版本；
   - 如果都没找到，而「音乐」显示的是英文名（例如把曾沛慈的「三分鐘熱度」显示为 *Fickle In Affection*），就用 [iTunes Search API](https://performance-partners.apple.com/search-api) 在台湾、香港、日本、韩国、大陆商店里按毫秒级时长找到同一首歌的原文歌名，再重新搜索。

   少于 3 行有效歌词的结果（如「纯音乐，请欣赏」占位）不算找到。找到的歌词缓存在 `~/Library/Caches/LyricsBar/`。
3. **显示与滚动**：在固定宽度内绘制当前这句歌词。放不下时，按「这句已经唱了多少」估算正在唱到的位置，把它保持在可见区域约 40% 处；遇到长间奏时，按字数估算实际演唱时长，避免滚得过慢。

> 注意：网易云音乐的接口不是官方公开 API，随时可能变化或失效。LRCLIB 和 iTunes Search API 是公开接口。歌词只在本地显示，不会上传任何个人数据；查询时只会把歌名、歌手、专辑和时长发送给上述歌词服务。

## 常见问题

**菜单栏完全看不到 LyricsBar**
多半是被刘海挡住了。确认它不在所有图标的最左边，或减少菜单栏上的其他图标。

**菜单里提示需要允许控制「音乐」**
之前点了「不允许」。点那条提示会打开「系统设置 → 隐私与安全性 → 自动化」，给 LyricsBar 打开「音乐」开关。也可以在终端执行下面的命令重置授权，再重新打开 LyricsBar：

```bash
tccutil reset AppleEvents local.lyricsbar
```

**重新编译后又弹出授权窗口**
本地临时签名每次编译都会变化，macOS 可能会再问一次，点允许即可。

**歌词配错或时间不准**
先试「重新搜索歌词」；时间整体偏早或偏晚，用「歌词提前 / 延后 0.2 秒」校正。

**清空歌词缓存**

```bash
rm -rf ~/Library/Caches/LyricsBar
```

**调试日志**

```bash
defaults write local.lyricsbar debug -bool true
log stream --predicate 'process == "LyricsBar"' | grep "LyricsBar:"
```

关闭调试日志：

```bash
defaults delete local.lyricsbar debug
```

## 项目结构

```
LyricsBar/
├── Sources/main.swift   # 全部源码：播放状态读取、歌词获取与解析、菜单栏绘制、设置菜单
├── Info.plist           # 应用信息（菜单栏 app、自动化权限说明）
└── build.sh             # 编译并打包成 build/LyricsBar.app
```
