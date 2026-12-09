# Kumone 汽水（个人分支）

这是 [missuo/kumone](https://github.com/missuo/kumone) v0.3.38 的个人自用分支，在保留网易云音乐全部功能的前提下，加入 **汽水音乐**（字节跳动 Soda Music）登录与播放。仅供个人侧载使用，不分发。

- App 名：Kumone 汽水；iOS Bundle ID：`com.ethan.kumone`（与原版 Kumone 共存）
- 构建：`.github/workflows/ios-unsigned.yml`（macos-26 / Xcode 26.x），产物为未签名 IPA，用全能签等工具自签安装。
- 应用内更新已关闭（上游 Release 不是本分支的更新）。

## 汽水功能在哪里

| 功能 | 位置 |
| --- | --- |
| 登录（扫码 / Cookie） | 「我的」页底部「汽水音乐」→ 登录；或 设置 →「汽水音乐」 |
| 搜索 | 搜索页结果上方的「网易云 / 汽水」切换（汽水：综合 / 单曲 / 歌单） |
| 播放 | 汽水歌曲与网易云歌曲共用同一个播放器、队列、歌词页 |
| 我喜欢 / 歌单 | 「我的」页「汽水 · 我喜欢的音乐」「汽水 · 创建的歌单」「汽水 · 收藏的歌单」 |
| 红心 | 汽水歌曲的红心直接写入汽水账号的「我喜欢」 |
| 听歌模式 | 「漫游」页右上角「汽水听歌模式」或「我的」页汽水区：默认 / 熟悉 / 新鲜 + 场景模式（列表实时取自汽水 `/luna/pc/feed/mode`），选中后作为无尽电台播放（`/luna/pc/feed/song-tab`） |

实现：`Sources/Kumone/Qishui/`。汽水歌曲/歌单在 Kumone 内用 **负数 ID**（= −汽水 ID）表示，`MusicAPI` 遇到负数 ID 转给汽水接口，其余照旧走网易云。

## 说明与限制

- **会员**：是否给完整音频由汽水服务器按你的账号决定（可在官方 App 看广告领取会员时长）；本分支不做任何 VIP 破解或伪装。无权限时提示「仅返回试听片段」。
- **签名服务**：搜索、播放等 PC 接口请求经第三方签名服务签名（SodaM 公共默认 `http://103.236.75.83:8899/sign`，与 Coda 相同）。发给签名服务的请求头里包含汽水登录 Cookie，签名服务方能看到它。
- 汽水加密音频会下载到临时目录解密后播放；暂不支持汽水歌曲离线下载、评论、歌手/专辑页。
- 听歌模式里隐藏了「音乐视频」「沉浸 0.8x」（视频流 / 需降速引擎），以及「双人一起听」「低价续费」。App 重启后恢复的漫游会回到网易云私人漫游，需重新选一次汽水模式。
- 扫码登录只有一台手机时：保存二维码到相册，在汽水 App「扫一扫」里从相册识别（是否支持以实际为准）。

## 许可

- Kumone 本体：LGPL-3.0（见 `LICENSE` / `COPYING`）。
- `Sources/Kumone/Qishui/` 中的汽水实现移植自 [Wow-CaiCai/Coda](https://github.com/Wow-CaiCai/Coda)（AGPL-3.0-or-later，协议参考 libresoda、guowenye/qishui-api），这些文件保持 AGPL-3.0-or-later。合并后的程序如对外分发须遵守 AGPL；本分支仅个人自用。
- React UMD（`QishuiVerificationAssets/`）：MIT。
